package com.gtick.g_tick_picture.camera

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.Context
import android.net.Uri
import android.os.Environment
import android.provider.MediaStore
import android.util.Log
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * 系统相机桥（2026-10-14 v0.22.0「拍照委托系统相机」）。
 *
 * 职责单一：把 Dart 给的临时文件绝对路径包成 FileProvider content URI，
 * 塞进 `ACTION_IMAGE_CAPTURE` 的 EXTRA_OUTPUT 拉起系统相机；
 * **挂起** Flutter 的 MethodChannel.Result，等 `onActivityResult`
 * 回来再完成它 —— 一次拍照就是一次调用，调用-返回语义最自然。
 *
 * 为什么不写成一个 Flutter 插件：与 MainActivity 里其他桥（Gallery /
 * Perf / Sensor）同款判断 —— 一个通道不值得单独一个 package + pubspec，
 * 挂在 Activity 上更简单、原生侧也好单独调试。
 *
 * 权限：拉起系统相机**不需要** CAMERA 权限（相机是别的 App 的事，
 * 我们只提供一个它可写的 URI + 一次性授权）—— 这是本方案白拿的
 * 收益之一：采集路径上少一个运行时权限。
 *
 * 生命周期：桥实例跟随 engine（configureFlutterEngine 建、
 * cleanUpFlutterEngine 收）。进程若在系统相机前台时被系统杀掉，
 * pendingResult 随之消失 —— 那种情况下 Dart 侧重进采集页会按
 * 「待收照片」逻辑从磁盘上的临时文件补救（SystemCameraLaunch），
 * 不依赖本桥的记忆。
 */
class SystemCameraBridge(private val activity: Activity) {

    private var pendingResult: MethodChannel.Result? = null
    private var pendingPath: String? = null

    /** 会话模式（v0.24.2）的 MediaStore 基线：启动时已有的最大图片 _id。 */
    private var pendingBaseline = -1L

    /** 会话开始的墙钟时间（v0.24.6 文件系统兜底的判据）。 */
    private var pendingSessionStartMs = 0L

    /** 会话开始时相机在用的目录集合（v0.24.6 文件系统兜底）。 */
    private var pendingDirs: Set<String> = emptySet()

    /**
     * 最近一次会话收图的诊断摘要（v0.24.6）。随结果回传 Dart 存本地，
     * 现场再出问题不用抓 logcat —— 「关于」面板里直接能看到。
     */
    private var lastDiag: String = ""

    /** 是否正等系统相机回来（防双启）。 */
    val isPending: Boolean get() = pendingResult != null

    /**
     * 拉起系统相机。
     *
     * @param path 临时文件的**绝对路径**（须在 FileProvider 声明目录下，
     *   即外部私有 files 的 gt_temp/）。authority 按包名拼，与 manifest
     *   的 `${applicationId}.fileprovider` 同一处真源。
     */
    fun launch(path: String, result: MethodChannel.Result) {
        if (pendingResult != null) {
            // 上一次还没回来就又要启 —— 拒绝，不让两个 result 交叉完成
            // （交叉的后果是 Dart 侧永远等不到返回）。
            result.error("ALREADY_RUNNING", "system camera is already running", null)
            return
        }
        val file = File(path)
        val uri: Uri = try {
            FileProvider.getUriForFile(
                activity,
                "${activity.packageName}.fileprovider",
                file,
            )
        } catch (e: IllegalArgumentException) {
            // 路径不在 provider 声明目录下（比如 Dart 侧算错了目录）。
            result.error("BAD_PATH", "temp file not under provider paths: $path", null)
            return
        }
        val intent = Intent(MediaStore.ACTION_IMAGE_CAPTURE).apply {
            putExtra(MediaStore.EXTRA_OUTPUT, uri)
            addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        }
        pendingResult = result
        pendingPath = path
        try {
            activity.startActivityForResult(intent, REQUEST_CODE)
        } catch (e: ActivityNotFoundException) {
            // 没有任何 App 能接相机 intent（极少数精简 ROM / 模拟器）。
            pendingResult = null
            pendingPath = null
            result.error("NO_CAMERA_APP", "no app can handle camera intent", null)
        }
    }

    /**
     * 连拍会话（2026-10-15 v0.24.2，老板反馈"拍完一张就退出来系统相机"）。
     *
     * `ACTION_IMAGE_CAPTURE` 一次 intent 只允许拍一张、拍完必回 —— 这是
     * Android 的 intent 契约，改不掉。要连拍就换 intent：
     * `INTENT_ACTION_STILL_IMAGE_CAMERA` 把系统相机以**普通拍照模式**拉起，
     * 用户想拍多少张拍多少张，按返回键才回到本 App；期间照片由相机 App
     * 自行落进媒体库（通常 DCIM/Camera）。
     *
     * 收图口径：启动前记 MediaStore 图片表的 max(_id) 做基线；回来后查
     * `_id > 基线` 的全部新图（按 _id 升序），连同 DATE_TAKEN 一起交回
     * Dart 侧复制入库。没有 EXTRA_OUTPUT、没有 FileProvider、不需要
     * 写授权 —— 但读媒体库需要 READ_MEDIA_IMAGES（相册导入同款权限，
     * Dart 侧 launchSession 前确认，没有就退回单张模式）。
     *
     * 已知取舍（写下来是为了将来不重新吵一遍）：
     *  · 会话期间**其他 App** 若也往媒体库里插了图，会一并收进来 ——
     *    现场动线里相机在前台时不干别的，接受。
     *  · App 在系统相机前台被杀 → 基线丢了，这批照片收不进来；
     *    照片还在相册里，用户可从「从相册导入」补收。接受。
     */
    fun launchSession(result: MethodChannel.Result) {
        if (pendingResult != null) {
            result.error("ALREADY_RUNNING", "system camera is already running", null)
            return
        }
        // ⚠️ 准备工作全程后台线程（v0.24.10）：collectCameraDirs 要**全表
        // 扫媒体库**（几千张照片时秒级），主线程跑会卡死 UI / ANR ——
        // 鸿蒙真机「点拍照没反应、App 进不去」就是它：点击 → 主线程冻结
        // → 系统弹无响应或用户以为坏了。查完回主线程再拉相机。
        Thread {
            val baseline = queryMaxImageId()
            if (baseline < 0) {
                activity.runOnUiThread {
                    result.error("MEDIA_QUERY_FAILED", "cannot read MediaStore images", null)
                }
                return@Thread
            }
            // 会话起点与「相机在用的目录」清单 —— 文件系统兜底扫描用
            // （见 scanCandidates / collectByFilesystem）。目录必须在
            // **会话开始时**收集：那时这些目录里已有旧照片，是相机 App
            // 真实在用的落点（各家 ROM 不同：DCIM/Camera、DCIM/100APP
            // 都有）。
            val startMs = System.currentTimeMillis()
            val dirs = collectCameraDirs()
            activity.runOnUiThread {
                // 竞态防御：后台准备期间用户又点了一次快门 —— 第二次
                // 调用在主线程会先看到 pendingResult==null 也起线程，
                // 回到这里时第一个已占位。拒绝后者（error 掉）。
                if (pendingResult != null) {
                    result.error("ALREADY_RUNNING", "system camera is already running", null)
                    return@runOnUiThread
                }
                pendingResult = result
                pendingBaseline = baseline
                pendingSessionStartMs = startMs
                pendingDirs = dirs
                val intent = Intent(MediaStore.INTENT_ACTION_STILL_IMAGE_CAMERA)
                try {
                    activity.startActivityForResult(intent, REQUEST_SESSION_CODE)
                    // ⚠️ 会话上下文立即落盘（v0.24.9）：拍照期间 App 在系统
                    // 相机的后台，低内存设备随时可能杀掉进程 —— 重启后靠
                    // 这份持久化上下文恢复收图（recoverSession），否则基线
                    // 丢失、照片永远收不进来。
                    savePendingSession(baseline, startMs, dirs)
                } catch (e: ActivityNotFoundException) {
                    pendingResult = null
                    pendingBaseline = -1L
                    result.error("NO_CAMERA_APP", "no app can handle still image camera intent", null)
                }
            }
        }.start()
    }

    // ── 会话上下文持久化（v0.24.9）────────────────────────────
    //
    // 收图的三要素（基线 / 起点 / 目录集合）原本只在内存 —— 进程被杀
    // 就全丢。存到本 App 自己的 SharedPreferences（与 Dart 的
    // shared_preferences 不是同一份文件，互不干扰）。Dart 侧同时记着
    // 「这次会话属于哪个项目」（camera.pending_session），两边合起来
    // 才能完成「重启 → 补收 → 入库到正确项目」。

    private fun savePendingSession(baseline: Long, startMs: Long, dirs: Set<String>) {
        try {
            activity.getSharedPreferences(PENDING_SP, Context.MODE_PRIVATE)
                .edit()
                .putLong("baseline", baseline)
                .putLong("startMs", startMs)
                .putString("dirs", dirs.joinToString("\u0001"))
                .putLong("at", System.currentTimeMillis())
                .apply()
        } catch (e: Exception) {
            Log.w(TAG, "save pending session failed: ${e.message}")
        }
    }

    private fun clearPendingSession() {
        try {
            activity.getSharedPreferences(PENDING_SP, Context.MODE_PRIVATE)
                .edit().clear().apply()
        } catch (e: Exception) {
            Log.w(TAG, "clear pending session failed: ${e.message}")
        }
    }

    private class PendingSessionContext(
        val baseline: Long,
        val startMs: Long,
        val dirs: Set<String>,
    )

    private fun readPendingSession(): PendingSessionContext? {
        return try {
            val sp = activity.getSharedPreferences(PENDING_SP, Context.MODE_PRIVATE)
            val baseline = sp.getLong("baseline", -1L)
            if (baseline < 0L) return null
            PendingSessionContext(
                baseline = baseline,
                startMs = sp.getLong("startMs", 0L),
                dirs = (sp.getString("dirs", "") ?: "")
                    .split('\u0001')
                    .filter { it.isNotBlank() }
                    .toSet(),
            )
        } catch (e: Exception) {
            null
        }
    }

    /**
     * 进程被杀后的会话恢复（v0.24.9）。
     *
     * 前提：[launchSession] 成功时把收图三要素写进了 SharedPreferences，
     * 且正常收图完成时会清掉 —— 所以这里**读得到 = 上次会话没收完**。
     * 恢复动作就是用持久化的三要素把 [collectNewImages] 原样再跑一遍：
     * 照片最终一定在相机目录里，文件系统轮询不依赖任何内存状态。
     *
     * 无 pending（正常收完 / 从没拍过）→ success(null)。
     */
    fun recoverSession(result: MethodChannel.Result) {
        val ctx = readPendingSession() ?: run {
            result.success(null)
            return
        }
        clearPendingSession()
        Thread {
            val shots = collectNewImages(ctx.baseline, ctx.startMs, ctx.dirs)
            val diag = lastDiag
            activity.runOnUiThread {
                result.success(mapOf("shots" to shots, "diag" to diag))
            }
        }.start()
    }

    /**
     * 会话开始时媒体库里的图片**父目录**去重 + DCIM/Pictures 根目录。
     *
     * 这是「相机在用哪些落点」的唯一可靠来源（不猜路径 —— 各家 ROM
     * 的相机目录名五花八门）。会话结束后拿它去扫文件系统。
     */
    private fun collectCameraDirs(): Set<String> {
        val dirs = linkedSetOf<String>()
        try {
            activity.contentResolver.query(
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                arrayOf(MediaStore.Images.Media.DATA),
                null,
                null,
                null,
            )?.use { cur ->
                val iPath = cur.getColumnIndex(MediaStore.Images.Media.DATA)
                if (iPath >= 0) {
                    while (cur.moveToNext()) {
                        val p = cur.getString(iPath) ?: continue
                        val parent = File(p).parent ?: continue
                        dirs.add(parent)
                    }
                }
            }
        } catch (e: Exception) {
            // 查不到就用公共目录兜底（下面的 DCIM/Pictures）
        }
        @Suppress("DEPRECATION")
        try {
            dirs.add(
                Environment.getExternalStoragePublicDirectory(
                    Environment.DIRECTORY_DCIM
                ).absolutePath
            )
            dirs.add(
                Environment.getExternalStoragePublicDirectory(
                    Environment.DIRECTORY_PICTURES
                ).absolutePath
            )
        } catch (e: Exception) {
            // 拿不到就算了，MediaStore 结果仍照常返回
        }
        // v0.24.7：相机存储可能被设到 **SD 卡等非主卷**，此时上面的
        // 公共目录（主卷）里根本不会有新照片。用本 App 在所有卷上的
        // media 目录反推卷根，把每个卷的 DCIM/Pictures 都纳入扫描。
        try {
            for (mediaDir in activity.getExternalMediaDirs()) {
                // /storage/VOL/Android/media/<pkg> → 上溯三层 = 卷根
                val volRoot = mediaDir?.parentFile?.parentFile?.parentFile ?: continue
                dirs.add(File(volRoot, Environment.DIRECTORY_DCIM).absolutePath)
                dirs.add(File(volRoot, Environment.DIRECTORY_PICTURES).absolutePath)
            }
        } catch (e: Exception) {
            // 个别 ROM 不给 media 目录 —— 主卷兜底仍在
        }
        Log.i(TAG, "session camera dirs(${dirs.size}): $dirs")
        return dirs
    }

    /**
     * **文件系统兜底**（v0.24.6 起；v0.24.7 改轮询到稳定）：扫会话期间
     * 相机目录里新增/改动的图片。
     *
     * 为什么必须有这一步：MediaStore 的可见性是**相机 App 通知**出来的，
     * 何时通知、通知几张全看 ROM。v0.24.5 在真机上仍出现「拍 3 张只收
     * 1 张」且**没有**触发「收到 N 张、只存下 M 张」提示 —— 说明原生
     * 交回的张数本来就等于入库张数，即**丢在收图阶段**，加长轮询窗口
     * 属于赌运气。
     *
     * 而文件系统是权威：照片最终一定躺在相机目录里（本 App 已持有
     * READ_MEDIA_IMAGES，读得到——否则 copy 也会失败）。
     *
     * 判据：会话开始时间之后**创建或修改**的图片文件（相机 App 落盘
     * 就在会话期间），mtime 升序。返回的 dateTakenMs 用 mtime 近似
     * （MediaStore 那边有真 DATE_TAKEN 时优先用它的）。
     *
     * 目录不可读（没权限 / 分区存储挡住）就跳过 —— 这层是兜底，
     * 失败不能影响 MediaStore 已经收到的部分。
     *
     * 线程约定：后台线程（内部会 sleep）。
     */
    private fun collectByFilesystem(
        sessionStartMs: Long,
        dirs: Set<String>,
        hasStoreEvidence: Boolean,
        diag: MutableList<String>,
    ): List<Map<String, Any?>> {
        if (sessionStartMs <= 0L || dirs.isEmpty()) return emptyList()
        // 「媒体库已经查到新图」= 用户确实拍了 → 给足等文件落盘的时间；
        // 媒体库也空则很可能是没拍，短等即收场（别让放弃拍照的用户干等）。
        val emptyWait =
            if (hasStoreEvidence) FS_EMPTY_WAIT_WHILE_SHOOTING_MS else FS_EMPTY_WAIT_MS
        var lastSig = ""
        var stable = 0
        var waited = 0L
        var rounds = 0
        var hits: List<FsHit> = emptyList()
        while (waited <= FS_MAX_WAIT_MS) {
            rounds++
            hits = scanCandidates(sessionStartMs, dirs)
            // 签名 = 路径 + 大小：相机还在写时大小会变，从而不判稳定。
            val sig = hits.joinToString("|") { "${it.path}#${it.size}" }
            if (hits.isEmpty()) {
                // 一个候选都没有：相机可能还在内存里憋着没落盘。
                if (waited >= emptyWait) break
                stable = 0
            } else if (sig == lastSig) {
                // 集合与大小连续几轮不变 = 写完了、也不会再多出来
                if (++stable >= FS_STABLE_ROUNDS) break
            } else {
                stable = 0
            }
            lastSig = sig
            if (!sleepOrGiveUp(FS_POLL_MS)) break
            waited += FS_POLL_MS
        }
        // 空文件（相机正在写 / 上次残骸）不入账
        val done = hits.filter { it.size > 0L }
        diag.add("文件系统 ${done.size} 张 / 扫 $rounds 轮 / 等 ${waited}ms")
        Log.i(
            TAG,
            "fs collect: ${done.size} file(s), candidates=${hits.size}, " +
                "rounds=$rounds waited=${waited}ms storeEvidence=$hasStoreEvidence"
        )
        return done.map {
            mapOf("path" to it.path, "dateTakenMs" to it.mtime)
        }
    }

    /** 一次目录扫描的候选（**含 size=0**：稳定性判据需要它）。 */
    private class FsHit(val path: String, val mtime: Long, val size: Long)

    /**
     * 扫一遍相机目录，返回会话期间创建/改动的图片候选。
     *
     * 两层：目录本身 + 它的直接子目录（相机照片不会更深）。目录名不猜 ——
     * 用会话开始时从媒体库收集到的真实目录集合（各家 ROM 不一样）。
     */
    private fun scanCandidates(
        sessionStartMs: Long,
        dirs: Set<String>,
    ): List<FsHit> {
        val found = mutableListOf<FsHit>()
        val seen = mutableSetOf<String>()
        for (dir in dirs) {
            val children = try {
                File(dir).listFiles()
            } catch (e: Exception) {
                null
            } ?: continue
            for (f in children) {
                val files: Sequence<File> = if (f.isDirectory) {
                    try {
                        f.listFiles()?.asSequence() ?: emptySequence()
                    } catch (e: Exception) {
                        emptySequence()
                    }
                } else {
                    sequenceOf(f)
                }
                for (file in files) {
                    if (!_looksLikeImage(file.name)) continue
                    val size = try {
                        if (!file.isFile) continue
                        file.length()
                    } catch (e: Exception) {
                        continue
                    }
                    val mtime = try {
                        file.lastModified()
                    } catch (e: Exception) {
                        continue
                    }
                    // 2 秒容差：部分机型在「会话开始」前一瞬就建好空文件、
                    // 拍完才写内容，时间戳会略早于起点。
                    if (mtime < sessionStartMs - 2000L) continue
                    if (!seen.add(file.absolutePath)) continue
                    found.add(FsHit(file.absolutePath, mtime, size))
                }
            }
        }
        found.sortBy { it.mtime }
        return found
    }

    private fun _looksLikeImage(name: String): Boolean {
        val dot = name.lastIndexOf('.')
        if (dot <= 0 || dot == name.length - 1) return false
        return when (name.substring(dot + 1).lowercase()) {
            "jpg", "jpeg", "png", "heic", "heif", "webp" -> true
            else -> false
        }
    }

    /** 启动前的 MediaStore 图片 max(_id)。表空回 0；查询失败回 -1（调用方报错）。 */
    private fun queryMaxImageId(): Long {
        try {
            activity.contentResolver.query(
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                arrayOf(MediaStore.Images.Media._ID),
                null,
                null,
                "${MediaStore.Images.Media._ID} DESC",
            )?.use { cur -> if (cur.moveToFirst()) return cur.getLong(0) }
        } catch (e: Exception) {
            // 权限被运行时收回 / 媒体库异常 —— 交由 Dart 侧退回单张模式
        }
        return -1L
    }

    /** 查基线之后新入媒体库的图片（_id 升序），带 DATE_TAKEN。 */
    @Suppress("DEPRECATION") // DATA 列虽废弃，仍是拿真实文件路径最省事的口
    private fun queryImagesAfter(baselineId: Long): List<Map<String, Any?>> {
        val out = mutableListOf<Map<String, Any?>>()
        try {
            activity.contentResolver.query(
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                arrayOf(
                    MediaStore.Images.Media._ID,
                    MediaStore.Images.Media.DATA,
                    MediaStore.Images.Media.DATE_TAKEN,
                ),
                "${MediaStore.Images.Media._ID} > ?",
                arrayOf(baselineId.toString()),
                "${MediaStore.Images.Media._ID} ASC",
            )?.use { cur ->
                val iPath = cur.getColumnIndexOrThrow(MediaStore.Images.Media.DATA)
                val iDate = cur.getColumnIndexOrThrow(MediaStore.Images.Media.DATE_TAKEN)
                while (cur.moveToNext()) {
                    val path = cur.getString(iPath)
                    if (path.isNullOrEmpty()) continue
                    val dateMs = if (cur.isNull(iDate)) null else cur.getLong(iDate)
                    out.add(mapOf("path" to path, "dateTakenMs" to dateMs))
                }
            }
        } catch (e: Exception) {
            // 查询失败 = 收不到图，返回已收到的部分（可能为空）；
            // 让「一张都没收下」走 cancelled 静默，而不是把会话报成错误。
        }
        return out
    }

    /**
     * 收会话期间相机新落盘的图片（三代判据，教训都留在这里）。
     *
     * **v0.24.4 的错法**：只在「首查为空」时重试，一查到非空就交卷。
     * 相机 App 是逐张往 MediaStore 索引的，按返回瞬间往往只索引了最先
     * 那张 —— 「非空」≠「收齐」，真机分别只收 1/3 与 2/3。
     *
     * **v0.24.5 的错法**：把「查到非空后继续轮询 3.5 秒」当成解法。
     * 仍然漏，且**没有**触发「收到 N 张、只存下 M 张」提示 —— 说明原生
     * 交回的张数本来就等于入库张数，丢在收图阶段，加长窗口只是赌机型。
     *
     * **v0.24.6**：加文件系统扫描兜底（媒体库可见性由相机 App 通知，
     * 靠不住；文件落盘才是事实）。**但只扫了一次**、且跳过 size=0 的
     * 文件 —— 用户「立刻返回」时最后一张还没写完盘，照样漏（老板 10-20
     * 「要等一下返回，照片才能进 App」）。
     *
     * **v0.24.7（当前）**：文件系统改成**轮询到稳定**（[collectByFilesystem]：
     * 文件集合与各文件大小连续两轮不变才算写完），并覆盖所有存储卷的
     * DCIM/Pictures。MediaStore 只作两件事：前置快查（尽早确认有无新图）
     * 与后置补时刻（真 DATE_TAKEN 优先于 mtime）。
     *
     * 代价与取舍：按返回后可能要等几秒（等待期间采集页 HUD 明写「正在
     * 收照片…」）。宁可多等，也不能让照片留在相册而 App 里没有 ——
     * 后者在现场等于「白拍」。
     *
     * 线程约定：**只允许在后台线程调用**（内部 sleep；UI 线程调用会 ANR）。
     */
    private fun collectNewImages(
        baselineId: Long,
        sessionStartMs: Long,
        dirs: Set<String>,
    ): List<Map<String, Any?>> {
        val diag = mutableListOf<String>()
        val polls = mutableListOf<Int>()

        // ① 媒体库前置快查：拿到 DATE_TAKEN（真快门时刻），顺带确认有无新图。
        var storeShots = queryImagesAfter(baselineId)
        polls.add(storeShots.size)
        if (storeShots.isEmpty()) {
            for (delayMs in EMPTY_POLL_MS) {
                if (!sleepOrGiveUp(delayMs)) break
                storeShots = queryImagesAfter(baselineId)
                polls.add(storeShots.size)
                if (storeShots.isNotEmpty()) break
            }
        }

        // ② 文件系统轮询到「写完 + 收齐」—— 不依赖媒体库索引，按返回即开始。
        //
        // 「用户到底拍没拍」决定空窗口等多久：媒体库已经看到新图 → 拍了；
        // 媒体库一张都没有但**在相机里待了≥2.5 秒** → 大概率也拍了（索引
        // 慢而已，拍一张再怎么快也要 1~2 秒）。两者都没有才按「没拍」短等。
        val dwellMs = System.currentTimeMillis() - sessionStartMs
        val likelyShot = storeShots.isNotEmpty() || dwellMs >= SHOOT_DWELL_MS
        diag.add("停留 ${dwellMs}ms")
        val fsShots = collectByFilesystem(
            sessionStartMs = sessionStartMs,
            dirs = dirs,
            hasStoreEvidence = likelyShot,
            diag = diag,
        )

        // ③ 媒体库后置再查一次：此刻索引大概率也齐了，能把 fs 项的 mtime
        //    换成真 DATE_TAKEN（排序与分组更准）。
        if (fsShots.isNotEmpty() || storeShots.isNotEmpty()) {
            val again = queryImagesAfter(baselineId)
            if (again.size > storeShots.size) {
                polls.add(again.size)
                storeShots = again
            }
        }

        val merged = mergeShots(storeShots, fsShots)
        Log.i(
            TAG,
            "session collect done: mediaStore=${storeShots.size} fs=${fsShots.size} " +
                "merged=${merged.size} polls=$polls"
        )
        lastDiag = "媒体库 ${storeShots.size} 张 / 文件系统 ${fsShots.size} 张 " +
            "→ 合并 ${merged.size} 张；媒体库快照 $polls；${diag.joinToString("；")}"
        return merged
    }

    /**
     * 用文件系统扫描结果补齐 MediaStore 结果（按绝对路径去重）。
     *
     * 优先用 MediaStore 项的 DATE_TAKEN（真快门时刻）；它缺失时才用
     * 文件系统项的 mtime（落盘时刻，近似）。最后按拍摄时刻升序 ——
     * ingest 的 seq 按这个顺序分配，交付时的「按时间」排序才对得上。
     */
    private fun mergeShots(
        storeShots: List<Map<String, Any?>>,
        fsShots: List<Map<String, Any?>>,
    ): List<Map<String, Any?>> {
        val byPath = LinkedHashMap<String, Map<String, Any?>>()
        for (s in fsShots) {
            val p = s["path"] as? String ?: continue
            byPath[p] = s
        }
        for (s in storeShots) {
            val p = s["path"] as? String ?: continue
            val date = s["dateTakenMs"]
            byPath[p] = if (date is Long && date > 0L) {
                s
            } else {
                // MediaStore 这条没有可信时刻 —— 保留 fs 的 mtime
                val prev = byPath[p]?.get("dateTakenMs")
                mapOf("path" to p, "dateTakenMs" to prev)
            }
        }
        return byPath.values.sortedBy { (it["dateTakenMs"] as? Long) ?: 0L }
    }

    /** 睡一觉再查；进程在被回收（Interrupted）时返回 false 让调用方立刻收工。 */
    private fun sleepOrGiveUp(delayMs: Long): Boolean = try {
        Thread.sleep(delayMs)
        true
    } catch (e: InterruptedException) {
        false
    }

    /**
     * MainActivity.onActivityResult 转发。
     *
     * 用户拍了 → RESULT_OK：交回 path，由 Dart 侧校验文件真的落下来了
     * （个别 ROM 不尊重 EXTRA_OUTPUT，返回 OK 但文件是空的 —— 那是
     * shot 错误，不是这里能看出来的）。
     * 用户返回 / 取消 → 非 OK：同样交回 path，Dart 侧静默收场。
     *
     * [data] 刻意不用：全尺寸原图走 EXTRA_OUTPUT 的文件，intent 回传的
     * data 要么是 null、要么只是缩略图（取证不够用）—— 不碰它，
     * 兜底逻辑全在 Dart 侧（见 SystemCameraLaunch 与 noImage 结局）。
     */
    @Suppress("UNUSED_PARAMETER")
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == REQUEST_CODE) {
            val result = pendingResult ?: return
            val path = pendingPath
            pendingResult = null
            pendingPath = null
            result.success(
                mapOf(
                    "ok" to (resultCode == Activity.RESULT_OK),
                    "path" to path,
                ),
            )
            return
        }
        if (requestCode == REQUEST_SESSION_CODE) {
            // resultCode 刻意不看：普通模式拉起的相机 App 返回值不承载
            // 语义（通常 CANCELED），收多少张只由媒体库增量说了算。
            val result = pendingResult ?: return
            pendingResult = null
            val baseline = pendingBaseline
            // ⚠️ 必须先把会话上下文**捕获成局部变量**再清字段：收图跑在
            // 后台线程里（下面），而这里清空 pending* —— 若后台线程回头
            // 去读字段就会拿到空值，文件系统兜底直接失效（v0.24.6 真踩过）。
            val sessionStartMs = pendingSessionStartMs
            val dirs = pendingDirs
            pendingBaseline = -1L
            pendingSessionStartMs = 0L
            pendingDirs = emptySet()
            // ⚠️ 收图两路口径（v0.24.7 定稿）：
            //  ① 文件系统**轮询到稳定**（[collectByFilesystem]）：相机是
            //     在用户按返回之后才把最后一张写完盘的，「立刻返回」时
            //     文件还没写完 —— 只扫一次必然漏（老板 10-20 反馈「要等
            //     一下返回才能进 App」正是这个时间差）。判据=文件集合与
            //     各文件大小连续两轮不变。
            //  ② MediaStore 只作前置快查与后置补时刻（真 DATE_TAKEN
            //     优先于文件 mtime）。
            // 查完回 UI 线程完成 Result（UI 线程 sleep 会 ANR）。
            // 两路都空 = 用户真的一张没拍就返回了 —— 空列表交回，
            // Dart 侧 cancelled 静默收场（反悔不是错误，不报错）。
            Thread {
                val shots = collectNewImages(baseline, sessionStartMs, dirs)
                val diag = lastDiag
                activity.runOnUiThread {
                    result.success(mapOf("shots" to shots, "diag" to diag))
                }
                // 收完图清掉持久化上下文：正常收图 = 恢复通道不再触发。
                // （清在 success 之后无所谓——恢复读取有「读到即清」的原子性。）
                clearPendingSession()
            }.start()
        }
    }

    private companion object {
        /// 取个高位值，避开 Flutter 插件注册表的 requestCode 区间。
        const val REQUEST_CODE = 0x5C01

        /// 连拍会话（v0.24.2）。
        const val REQUEST_SESSION_CODE = 0x5C02

        /// adb logcat 过滤标签（`adb logcat -s SystemCamera` 看收图过程）。
        private const val TAG = "SystemCamera"

        /// 会话上下文持久化的 SharedPreferences 文件名（v0.24.9）。
        private const val PENDING_SP = "syscam_pending"

        /// 首查为空时的短确认窗口（ms）：区分「真没拍」与「索引还没来」。
        private val EMPTY_POLL_MS = longArrayOf(400L, 500L)

        /// 文件系统扫描的轮询间隔（ms）。
        private const val FS_POLL_MS = 500L

        /// 文件集合与各文件大小连续这么多轮不变 = 相机写完了、不会再多。
        /// 取 3 轮（1.5s）：相机写大图偶有卡顿，2 轮容易把「写一半」误判成写完。
        private const val FS_STABLE_ROUNDS = 3

        /// 一个候选都没发现、且媒体库也没有新图时，等这么久就收场（ms）。
        /// 这种情况多半是用户进相机看了看没拍 —— 别让人干等。
        private const val FS_EMPTY_WAIT_MS = 2000L

        /// 一个候选都没发现，但**媒体库已查到新图**（用户确实拍了，只是
        /// 文件还没落盘 / 还没扫到）—— 给足写作窗口（v0.24.7 真机教训：
        /// 用户「拍完立刻返回」时最后一张可能几秒后才写完）。
        private const val FS_EMPTY_WAIT_WHILE_SHOOTING_MS = 8000L

        /// 文件系统轮询的总上限（ms）—— 低端机写多张大图可能很慢，兜底用。
        private const val FS_MAX_WAIT_MS = 15000L

        /// 在相机里停留超过这么久，就认为「用户大概率拍了」（即便媒体库
        /// 还一张都没索引到，也只是索引慢）。用于决定文件系统空窗口长度。
        private const val SHOOT_DWELL_MS = 2500L
    }
}
