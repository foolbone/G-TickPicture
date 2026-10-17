package com.gtick.g_tick_picture.camera

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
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
        val baseline = queryMaxImageId()
        if (baseline < 0) {
            result.error("MEDIA_QUERY_FAILED", "cannot read MediaStore images", null)
            return
        }
        pendingResult = result
        pendingBaseline = baseline
        // 会话起点与「相机在用的目录」清单 —— 文件系统兜底扫描用（见
        // scanDirsForNewFiles）。目录必须在**会话开始时**收集：那时这些
        // 目录里已有旧照片，是相机 App 真实在用的落点（各家 ROM 不同：
        // DCIM/Camera、DCIM/100APP、DCIM/… 都有）。
        pendingSessionStartMs = System.currentTimeMillis()
        pendingDirs = collectCameraDirs()
        val intent = Intent(MediaStore.INTENT_ACTION_STILL_IMAGE_CAMERA)
        try {
            activity.startActivityForResult(intent, REQUEST_SESSION_CODE)
        } catch (e: ActivityNotFoundException) {
            pendingResult = null
            pendingBaseline = -1L
            result.error("NO_CAMERA_APP", "no app can handle still image camera intent", null)
        }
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
        return dirs
    }

    /**
     * **文件系统兜底**（v0.24.6）：扫会话期间相机目录里新增/改动的图片。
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
     */
    private fun scanDirsForNewFiles(
        sessionStartMs: Long,
        dirs: Set<String>,
    ): List<Map<String, Any?>> {
        if (sessionStartMs <= 0L || dirs.isEmpty()) return emptyList()
        val found = mutableListOf<Map<String, Any?>>()
        val seen = mutableSetOf<String>()
        for (dir in dirs) {
            val root = File(dir)
            val children = try {
                root.listFiles()
            } catch (e: Exception) {
                null
            } ?: continue
            for (f in children) {
                // 扫两层：目录本身 + 它的直接子目录（相机照片不会更深）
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
                    if (!file.isFile) continue
                    if (!_looksLikeImage(file.name)) continue
                    // 空文件 = 相机还在写（或上次拍照的残骸），不入账
                    val len = try {
                        file.length()
                    } catch (e: Exception) {
                        0L
                    }
                    if (len <= 0L) continue
                    val mtime = try {
                        file.lastModified()
                    } catch (e: Exception) {
                        continue
                    }
                    // 2 秒容差：部分机型在「会话开始」前一瞬就建好空文件、
                    // 拍完才写内容，时间戳会略早于起点。
                    if (mtime < sessionStartMs - 2000L) continue
                    if (!seen.add(file.absolutePath)) continue
                    found.add(
                        mapOf("path" to file.absolutePath, "dateTakenMs" to mtime)
                    )
                }
            }
        }
        found.sortBy { it["dateTakenMs"] as Long }
        Log.i(TAG, "fs fallback: ${found.size} file(s) since session start")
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
     * 收会话期间新入媒体库的图片 —— **等「收不动了」再交卷**（v0.24.5）。
     *
     * v0.24.4 的判据错在哪：只在「首查为空」时重试，一查到非空就交卷。
     * 相机 App 是**逐张**往 MediaStore 索引的 —— 用户按返回的瞬间往往
     * 只索引了最先那一张，后两张还在路上。「非空」不等于「收齐」，
     * 症状就是真机 10-17 复测的「拍 3 张只存 1 张」「补拍 3 张只挂 2 张」
     * （两次少的张数不同，恰好等于首查索引到的张数）。
     *
     * 现在的判据：
     *  · **首查为空** → 短确认窗口 [EMPTY_POLL_MS]（共约 0.9s）：区分
     *    「用户真没拍」与「索引还没来」。用尽仍空 = 真没拍。
     *  · **首查非空** → 收集窗口 [COLLECT_POLL_MS]（共约 3.5s）：每轮
     *    查询都是**全量** `_id > 基线`，所以只取最后一次结果即可（不累加，
     *    累加会重复计数）。窗口结束取当时最新的那份。
     *  · **提前收工**（优化）：最新一张的拍摄时刻距今已 ≥ [SETTLED_AGE_MS]
     *    且连续 [STABLE_ROUNDS] 轮数量没增长 —— 说明这批照片都是老早
     *    拍的、索引早该齐了，不必空等满窗口。
     *
     * 代价与取舍：按返回后最多多等约 3.5 秒（采集页 HUD 上明写「正在收
     * 照片…」，等待是可见的）。宁可多等几秒，也不能让照片留在相册而 App
     * 里没有 —— 后者在现场等于「白拍」，是这个坑第一版没想清楚的。
     *
     * 线程约定：**只允许在后台线程调用**（内部 sleep；UI 线程调用会 ANR）。
     *
     * ⚠️ v0.24.6：**轮询只是主路，文件系统扫描才是权威兜底**。真机
     * 10-17 复测仍是「拍 3 张只存 1 张」，而且没有触发「收到 N 张、只存
     * 下 M 张」提示 —— 说明原生交回的张数本来就等于入库张数，照片丢在
     * 收图阶段：MediaStore 的可见性完全由相机 App 通知，几秒内不一定
     * 通知齐，单纯加长窗口是赌机型。所以窗口跑完（无论收几张）**一律**
     * 再扫一遍相机目录（[scanDirsForNewFiles]）并按路径去重合并 ——
     * 文件已经在盘上，就一定要收进来。
     */
    private fun collectNewImages(
        baselineId: Long,
        sessionStartMs: Long,
        dirs: Set<String>,
    ): List<Map<String, Any?>> {
        val polls = mutableListOf<Int>()
        var shots = queryImagesAfter(baselineId)
        polls.add(shots.size)
        var waited = 0L
        if (shots.isEmpty()) {
            for (delayMs in EMPTY_POLL_MS) {
                if (!sleepOrGiveUp(delayMs)) break
                waited += delayMs
                val now = queryImagesAfter(baselineId)
                polls.add(now.size)
                if (now.isNotEmpty()) {
                    shots = now
                    break
                }
            }
        }
        if (shots.isNotEmpty()) {
            var stable = 0
            for (delayMs in COLLECT_POLL_MS) {
                if (!sleepOrGiveUp(delayMs)) break
                waited += delayMs
                val now = queryImagesAfter(baselineId)
                polls.add(now.size)
                if (now.size > shots.size) {
                    Log.i(TAG, "session collect: ${shots.size} -> ${now.size} @ ${waited}ms")
                    stable = 0
                } else {
                    stable++
                }
                shots = now // 全量查询，取最新的那份
                val age = newestShotAgeMs(shots)
                if (stable >= STABLE_ROUNDS && age != null && age >= SETTLED_AGE_MS) {
                    Log.i(TAG, "session collect settled: ${shots.size} shots @ ${waited}ms")
                    break
                }
            }
        }

        // ⭐ 文件系统兜底：把 MediaStore 没通知到的那些补回来。
        val fromStore = shots.size
        val merged = mergeWithFilesystem(shots, sessionStartMs, dirs)
        Log.i(
            TAG,
            "session collect done: mediaStore=$fromStore merged=${merged.size} " +
                "polls=$polls waited=${waited}ms"
        )
        lastDiag = "媒体库 ${fromStore} 张 → 合并后 ${merged.size} 张；" +
            "轮询快照 $polls；等待 ${waited}ms"
        return merged
    }

    /**
     * 用文件系统扫描结果补齐 MediaStore 结果（按绝对路径去重，
     * MediaStore 的条目优先 —— 它带真 DATE_TAKEN）。
     */
    private fun mergeWithFilesystem(
        storeShots: List<Map<String, Any?>>,
        sessionStartMs: Long,
        dirs: Set<String>,
    ): List<Map<String, Any?>> {
        val seen = mutableSetOf<String>()
        val out = mutableListOf<Map<String, Any?>>()
        for (s in storeShots) {
            val p = s["path"] as? String ?: continue
            if (seen.add(p)) out.add(s)
        }
        for (s in scanDirsForNewFiles(sessionStartMs, dirs)) {
            val p = s["path"] as? String ?: continue
            if (seen.add(p)) out.add(s)
        }
        return out
    }

    /** 睡一觉再查；进程在被回收（Interrupted）时返回 false 让调用方立刻收工。 */
    private fun sleepOrGiveUp(delayMs: Long): Boolean = try {
        Thread.sleep(delayMs)
        true
    } catch (e: InterruptedException) {
        false
    }

    /** 已收到的图里最新一张的拍摄时刻距今多少毫秒；无 DATE_TAKEN 返回 null。 */
    private fun newestShotAgeMs(shots: List<Map<String, Any?>>): Long? {
        val newest = shots.mapNotNull { it["dateTakenMs"] as? Long }.maxOrNull()
            ?: return null
        return System.currentTimeMillis() - newest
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
            // ⚠️ 收图两路并行口径（2026-10-17 v0.24.6 定稿）：
            //  ① 主路 MediaStore 增量：轮询到「收不动了」为止
            //     （[collectNewImages] 里的空→短窗口 / 非空→收集窗口）；
            //  ② 兜底**文件系统扫描**：媒体库的可见性由相机 App 通知，
            //     几秒内不一定通知齐（真机 10-17：拍 3 张只收 1 张且没有
            //     「收到 N 张只存下 M 张」提示，说明原生就只交回 1 张）。
            //     照片只要落盘就必须收进来，所以窗口跑完一律再扫一遍相机
            //     目录并按路径去重合并（[scanDirsForNewFiles]）。
            // 查完回 UI 线程完成 Result（UI 线程 sleep 会 ANR）。
            // 两路都空 = 用户真的一张没拍就返回了 —— 空列表交回，
            // Dart 侧 cancelled 静默收场（反悔不是错误，不报错）。
            Thread {
                val shots = collectNewImages(baseline, sessionStartMs, dirs)
                val diag = lastDiag
                activity.runOnUiThread {
                    result.success(mapOf("shots" to shots, "diag" to diag))
                }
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

        /// 首查为空时的短确认窗口（ms）：区分「真没拍」与「索引还没来」。
        private val EMPTY_POLL_MS = longArrayOf(400L, 500L)

        /// 首查非空时的收集窗口（ms，**每轮间隔**）：7 轮共约 3.5s。
        private val COLLECT_POLL_MS =
            longArrayOf(500L, 500L, 500L, 500L, 500L, 500L, 500L)

        /// 连续多少轮数量没增长，才认作「索引不再来了」。
        private const val STABLE_ROUNDS = 3

        /// 提前收工门槛：最新一张拍摄于这么久之前（ms）。见
        /// [collectNewImages] 的「提前收工」段。
        private const val SETTLED_AGE_MS = 3500L
    }
}
