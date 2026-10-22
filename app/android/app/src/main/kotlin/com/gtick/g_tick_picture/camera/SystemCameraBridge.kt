package com.gtick.g_tick_picture.camera

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.util.Log
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.RandomAccessFile
import java.util.UUID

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
 *
 * ── 渐进式收图（2026-10-21 v0.24.11）────────────────────────
 * 老板反馈「拍照后要等很长时间才能在 App 里看到照片」。收图原来是一
 * 口闷等：文件系统轮询到**完全稳定**才一次性交回，ingest 串在其后
 * —— 第一张照片也要等整批收完才露面。现在拆两段：
 *   ① 首批：文件集合与大小连续两轮不变（800ms）即交回，ingest 立刻
 *      开搬（页面同步显示「正在收图… 已 N 张」）；
 *   ② 兜底 sweep：后台继续轮询最多 15s，**新出现**或**大小变了**的
 *      文件经 [pushLateShots] 推给 Dart 补收。「大小变了」的那一张
 *      走修复（重拷 + 重算指纹/缩略图）—— 渐进式的唯一数据风险是
 *      「交回时相机其实还没写完」，sweep 就是把这个风险闭环掉。
 */
class SystemCameraBridge(
    private val activity: Activity,
    private val messenger: BinaryMessenger,
) {

    private var pendingResult: MethodChannel.Result? = null
    private var pendingPath: String? = null

    /** 会话模式（v0.24.2）的 MediaStore 基线：启动时已有的最大图片 _id。 */
    private var pendingBaseline = -1L

    /** 会话开始的墙钟时间（v0.24.6 文件系统兜底的判据）。 */
    private var pendingSessionStartMs = 0L

    /** 会话开始时相机在用的目录集合（v0.24.6 文件系统兜底）。 */
    private var pendingDirs: Set<String> = emptySet()

    /**
     * 当前会话的稳定身份（2026-10-21）。
     *
     * 晚到推送/收尾都必须带它：用户 30 秒内连开两场时，原生 `sessionGen`
     * 只能保证旧 sweep 不覆盖收尾；Dart 侧靠 sessionId 才能把旧场的晚到
     * 照片归到旧项目，而不是写进新场。
     *
     * 恢复路径从持久化上下文里读回同一个 id（否则重启后补收的照片无法
     * 与首批去重）。
     */
    private var pendingSessionId: String = ""

    /**
     * 最近一次会话收图的诊断摘要（v0.24.6）。随结果回传 Dart 存本地，
     * 现场再出问题不用抓 logcat —— 「关于」面板里直接能看到。
     */
    private var lastDiag: String = ""

    /** 是否正等系统相机回来（防双启）。 */
    val isPending: Boolean get() = pendingResult != null

    /**
     * 会话代号（v0.24.11 防新旧会话重叠）：每次 [launchSession] 自增。
     * sweep 线程记下自己属于哪一代，收尾时发现已被取代就**不推 isFinal、
     * 不清持久化上下文** —— 那会把新会话的恢复上下文和 Dart 侧的收尾
     * 状态一起毁掉。晚到批次照推（同一张会同时被新会话首批与旧 sweep
     * 看到，Dart 侧按原图路径去重：已入库的直接复用 id）。
     */
    @Volatile private var sessionGen: Int = 0

    /// native→Dart 晚到推送通道（v0.24.11）。与 Dart 侧 [SystemCameraService]
    /// 注册 handler 的是同一条通道（双向：Dart→native 的调用由 MainActivity 接）。
    private val pushChannel: MethodChannel by lazy {
        MethodChannel(messenger, SYSTEM_CAMERA_CHANNEL)
    }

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
        // ⚠️ 准备工作全程后台线程（v0.24.10）：collectCameraDirs 要扫媒体库
        // （几千张照片时秒级），主线程跑会卡死 UI / ANR —— 鸿蒙真机
        // 「点拍照没反应、App 进不去」就是它：点击 → 主线程冻结 → 系统
        // 弹无响应或用户以为坏了。查完回主线程再拉相机。
        // v0.24.11：collectCameraDirs 自身也改了取材（见其注释），大相册
        // 不再全表扫，这里的后台线程是双保险。
        Thread {
            // 会话代号自增：正在跑的旧 sweep 收尾时据此让位（见 startSweeper
            // 的 finally）。放在准备线程最前面 —— 就算 MEDIA_QUERY_FAILED，
            // 旧 sweep 也已经不该再代表「当前会话」收尾了。
            sessionGen++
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
            val sessionId = UUID.randomUUID().toString()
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
                pendingSessionId = sessionId
                val intent = Intent(MediaStore.INTENT_ACTION_STILL_IMAGE_CAMERA)
                try {
                    activity.startActivityForResult(intent, REQUEST_SESSION_CODE)
                    // ⚠️ 会话上下文立即落盘（v0.24.9）：拍照期间 App 在系统
                    // 相机的后台，低内存设备随时可能杀掉进程 —— 重启后靠
                    // 这份持久化上下文恢复收图（recoverSession），否则基线
                    // 丢失、照片永远收不进来。
                    savePendingSession(baseline, startMs, dirs, sessionId)
                } catch (e: ActivityNotFoundException) {
                    pendingResult = null
                    pendingBaseline = -1L
                    pendingSessionId = ""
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

    private fun savePendingSession(
        baseline: Long,
        startMs: Long,
        dirs: Set<String>,
        sessionId: String,
    ) {
        try {
            activity.getSharedPreferences(PENDING_SP, Context.MODE_PRIVATE)
                .edit()
                .putLong("baseline", baseline)
                .putLong("startMs", startMs)
                .putString("dirs", dirs.joinToString("\u0001"))
                .putString("sessionId", sessionId)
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
        val sessionId: String,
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
                // 老版本（v0.24.11 之前）没有这个键：生成一个兜底 id，
                // 保证恢复链路仍能带上身份（不与任何在跑的会话重合）。
                sessionId = sp.getString("sessionId", "")
                    ?.takeIf { it.isNotBlank() }
                    ?: UUID.randomUUID().toString(),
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
     * 恢复动作就是用持久化的三要素把收图原样再跑一遍：
     * 照片最终一定在相机目录里，文件系统轮询不依赖任何内存状态。
     *
     * ⚠️ v0.24.11：恢复走**完整口径**（progressive=false，一轮交完）——
     * 恢复发生在启动期，没有页面挂着等「首批先显示」，渐进式没有受益
     * 人，反而多一条晚到通道要接。渐进式只服务于「用户正等着看照片」
     * 的正常会话路径。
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
            val collected = collectNewImages(
                baselineId = ctx.baseline,
                sessionStartMs = ctx.startMs,
                dirs = ctx.dirs,
                progressive = false,
                sessionId = ctx.sessionId,
                deliverFirstBatch = false,
            )
            val diag = lastDiag
            activity.runOnUiThread {
                result.success(
                    mapOf(
                        "shots" to collected.shots,
                        "diag" to diag,
                        // 恢复走完整口径（一轮收完），没有后台 sweep。
                        "sweeping" to false,
                        // 恢复沿用被杀会话的 id：Dart 侧才能把补收照片
                        // 归回同一个项目/批次（2026-10-21）。
                        "sessionId" to ctx.sessionId,
                    )
                )
            }
        }.start()
    }

    /**
     * 会话开始时相机在用的**父目录**集合（v0.24.11 改取材）。
     *
     * 这是「相机在用哪些落点」的唯一可靠来源（不猜路径 —— 各家 ROM
     * 的相机目录名五花八门）。会话结束后拿它去扫文件系统。
     *
     * v0.24.11 前的取法是**全表扫**（每张照片的 DATA 父目录去重）：
     * 几千张的大相册上要 0.5~2s，且它跑在「点快门 → 相机打开」之间 ——
     * 老板感知到的「打开相机慢」有一部分是它。现在三层取材：
     *   ① 相册总量 < [FULL_SCAN_BELOW] 才全表扫（小相册扫全表本就便宜，
     *       fidelity 最高）；
     *   ② 大相册只取**最近 [RECENT_DIRS_LIMIT] 张**的父目录 —— 相机
     *      几乎必然落在最近用过的目录里；
     *   ③ 历史目录并集（[DIRS_SP] 持久化，跨会话累积，冷门目录第一次
     *      漏了，之后每次会话都补上）+ 各存储卷的 DCIM/Pictures 兜底。
     * 媒体库路径收图不依赖这个集合（那路查的是 _id 增量），这里只是
     * 文件系统兜底的扫描范围 —— 漏一个冷门目录的代价是「退回旧的
     * 媒体库可见性」，不是丢照片。
     */
    private fun collectCameraDirs(): Set<String> {
        val dirs = linkedSetOf<String>()
        val total = queryImageCount()
        val recentOnly = total >= FULL_SCAN_BELOW
        try {
            val uri = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
            val cursor = if (recentOnly) {
                activity.contentResolver.query(
                    uri,
                    arrayOf(MediaStore.Images.Media.DATA),
                    null,
                    null,
                    "${MediaStore.Images.Media._ID} DESC LIMIT $RECENT_DIRS_LIMIT",
                )
            } else {
                activity.contentResolver.query(
                    uri,
                    arrayOf(MediaStore.Images.Media.DATA),
                    null,
                    null,
                    null,
                )
            }
            cursor?.use { cur ->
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
        // 历史目录并集（跨会话累积，上限 MAX_PERSISTED_DIRS 条）
        dirs.addAll(readPersistedDirs())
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
        savePersistedDirs(dirs)
        Log.i(
            TAG,
            "session camera dirs(${dirs.size}): total=$total recentOnly=$recentOnly dirs=$dirs"
        )
        return dirs
    }

    /** 媒体库图片总量（-1 = 查不到，按小相册处理：全表扫）。 */
    private fun queryImageCount(): Int {
        return try {
            activity.contentResolver.query(
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                arrayOf(MediaStore.Images.Media._ID),
                null,
                null,
                null,
            )?.use { cur -> cur.count } ?: -1
        } catch (e: Exception) {
            -1
        }
    }

    private fun readPersistedDirs(): Set<String> {
        return try {
            val sp = activity.getSharedPreferences(DIRS_SP, Context.MODE_PRIVATE)
            (sp.getString("union", "") ?: "")
                .split('\u0001')
                .filter { it.isNotBlank() }
                .toSet()
        } catch (e: Exception) {
            emptySet()
        }
    }

    private fun savePersistedDirs(dirs: Set<String>) {
        try {
            val sp = activity.getSharedPreferences(DIRS_SP, Context.MODE_PRIVATE)
            val old = sp.getString("union", "") ?: ""
            val merged = linkedSetOf<String>()
            merged.addAll(dirs)
            merged.addAll(old.split('\u0001').filter { it.isNotBlank() })
            val capped = merged.take(MAX_PERSISTED_DIRS)
            sp.edit().putString("union", capped.joinToString("\u0001")).apply()
        } catch (e: Exception) {
            Log.w(TAG, "save persisted dirs failed: ${e.message}")
        }
    }

    /**
     * **文件系统兜底**（v0.24.6 起；v0.24.7 改轮询到稳定；v0.24.11 拆首批
     * + sweep）：扫会话期间相机目录里新增/改动的图片。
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
     *
     * @param stableRounds 连续多少轮「集合 + 大小」不变才算稳定。
     *   渐进式首批用 2（800ms，尽快让 ingest 开搬）；完整口径用 3。
     */
    private fun collectByFilesystem(
        sessionStartMs: Long,
        dirs: Set<String>,
        hasStoreEvidence: Boolean,
        stableRounds: Int,
        diag: MutableList<String>,
    ): List<FsHit> {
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
                // ⚠️ 渐进式下「空」不能提前交卷 —— 交了 Dart 就按 cancelled
                // 静默收场，用户真拍的照片就漏了。必须等满空窗口。
                if (waited >= emptyWait) break
                stable = 0
            } else if (sig == lastSig) {
                // 集合与大小连续几轮不变 = 写完了、也不会再多出来
                if (++stable >= stableRounds) break
            } else {
                stable = 0
            }
            lastSig = sig
            if (!sleepOrGiveUp(FS_POLL_MS)) break
            waited += FS_POLL_MS
        }
        // 空文件（相机正在写 / 上次残骸）与**尚未写完**的 JPEG 不入账。
        // 判据不能只看大小：部分相机先预分配文件长度再顺序写内容，
        // 大小从一开始就是最终值 —— 只看大小会把半成品当完整交回。
        val done = hits.filter { it.size > 0L && isCompleteImage(File(it.path)) }
        diag.add("文件系统 ${done.size} 张 / 扫 $rounds 轮 / 等 ${waited}ms")
        Log.i(
            TAG,
            "fs collect: ${done.size} file(s), candidates=${hits.size}, " +
                "rounds=$rounds waited=${waited}ms storeEvidence=$hasStoreEvidence"
        )
        return done
    }

    /** 一次目录扫描的候选（**含 size=0**：稳定性判据需要它）。 */
    private class FsHit(val path: String, val mtime: Long, val size: Long)

    /** 一次收图的结果：首批照片 + 是否已启动后台 sweep（2026-10-21）。 */
    private class CollectResult(
        val shots: List<Map<String, Any?>>,
        val sweepStarted: Boolean,
    )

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
            // 2026-10-21：历史目录并集可能把截图/微信/下载目录带进来，
            // 那些目录里的新图不是相机拍的 —— 不扫，避免误收进项目。
            if (isIgnoredName(File(dir).name)) continue
            val children = try {
                File(dir).listFiles()
            } catch (e: Exception) {
                null
            } ?: continue
            for (f in children) {
                if (isIgnoredName(f.name)) continue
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
                    if (isIgnoredName(file.name)) continue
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

    /// 隐藏文件/目录 + 已知非相机目录（截图/微信/下载/缩略图缓存）。
    private fun isIgnoredName(name: String): Boolean {
        if (name.startsWith(".")) return true
        val lower = name.lowercase()
        if (lower.startsWith("screenshot")) return true
        return lower in NON_CAMERA_DIR_NAMES
    }

    private fun _looksLikeImage(name: String): Boolean {
        val dot = name.lastIndexOf('.')
        if (dot <= 0 || dot == name.length - 1) return false
        return when (name.substring(dot + 1).lowercase()) {
            "jpg", "jpeg", "png", "heic", "heif", "webp" -> true
            else -> false
        }
    }

    /**
     * 文件是否已经写完（2026-10-21）。
     *
     * JPEG 必须以 `FF D9`（EOI）结尾。部分相机先预分配文件长度、再顺序
     * 写内容 —— 只看 size 会把"大小已到位但内容没写完"的半成品当完整，
     * 首批交回后 sweep 又看不到大小变化，截断图就永久留在项目里。
     *
     * HEIC/PNG/WebP 没有统一尾标，返回 true（由大小/稳定轮询判断）。
     * 读失败一律 false —— 宁可这轮不收，也不能把半成品交出去。
     */
    private fun isCompleteImage(f: File): Boolean {
        val name = f.name.lowercase()
        if (!name.endsWith(".jpg") && !name.endsWith(".jpeg")) return true
        return try {
            val len = f.length()
            if (len < 4L) return false
            RandomAccessFile(f, "r").use { raf ->
                // 末尾 16 字节内找 FFD9：个别相机会在 EOI 后补零/对齐字节，
                // 只认最后两字节会把完整照片误判成半成品。
                val tailLen = minOf(16L, len).toInt()
                val tail = ByteArray(tailLen)
                raf.seek(len - tailLen)
                raf.readFully(tail)
                for (i in 0 until tailLen - 1) {
                    val b1 = tail[i].toInt() and 0xFF
                    val b2 = tail[i + 1].toInt() and 0xFF
                    if (b1 == 0xFF && b2 == 0xD9) return true
                }
                false
            }
        } catch (e: Throwable) {
            false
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
        // API 29+：is_pending=1 是相机 App 还没写完的行，不能当成品收。
        // 个别 ROM 不维护该列（恒 0），过滤不影响正常照片。
        val selection = if (Build.VERSION.SDK_INT >= 29) {
            "${MediaStore.Images.Media._ID} > ? AND " +
                "${MediaStore.MediaColumns.IS_PENDING} = 0"
        } else {
            "${MediaStore.Images.Media._ID} > ?"
        }
        try {
            activity.contentResolver.query(
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                arrayOf(
                    MediaStore.Images.Media._ID,
                    MediaStore.Images.Media.DATA,
                    MediaStore.Images.Media.DATE_TAKEN,
                ),
                selection,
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
     * 收会话期间相机新落盘的图片（四代判据，教训都留在这里）。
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
     * **v0.24.7**：文件系统改成**轮询到稳定**（[collectByFilesystem]：
     * 文件集合与各文件大小连续几轮不变才算写完），并覆盖所有存储卷的
     * DCIM/Pictures。MediaStore 只作两件事：前置快查（尽早确认有无新图）
     * 与后置补时刻（真 DATE_TAKEN 优先于 mtime）。
     *
     * **v0.24.11（当前）**：渐进式。首批 = 连续两轮稳定（800ms）即交回，
     * ingest 立刻开搬；sweep 在后台继续盯**新出现/大小变了**的文件，
     * 经 [pushLateShots] 推给 Dart 补收或修复。等待期间采集页 HUD
     * 明写「正在收图… 已 N 张」—— 用户始终知道照片在进来。
     * 宁可多等，也不能让照片留在相册而 App 里没有 —— 后者在现场等于
     * 「白拍」。
     *
     * 线程约定：**只允许在后台线程调用**（内部 sleep；UI 线程调用会 ANR）。
     */
    private fun collectNewImages(
        baselineId: Long,
        sessionStartMs: Long,
        dirs: Set<String>,
        progressive: Boolean,
        sessionId: String,
        deliverFirstBatch: Boolean = false,
    ): CollectResult {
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

        // ①.5 v0.24.16：媒体库里**已完整**的照片立即交付，不等文件系统稳定。
        //
        // 真机反馈（10-22）：返回 App 后「要等一会才看到照片」。根因是
        // 首批被 collectByFilesystem 的稳定窗口卡住 —— 相机返回后常继续
        // 改写文件（补 EXIF/GPS/重命名），整套候选集连续几轮不稳定，首批
        // 最坏被拖到 FS_MAX_WAIT_MS（15s）。而媒体库项在下面 isCompleteImage
        // （JPEG EOI 校验）通过就是完整照片：先收先入库，照片一张张出现；
        // 没索引到的交给 fs 轮询 + sweep。
        val deliveredNow = LinkedHashMap<String, Long>()
        if (progressive && deliverFirstBatch && storeShots.isNotEmpty()) {
            val ready = storeShots.filter { s ->
                val p = s["path"] as? String
                p != null && isCompleteImage(File(p))
            }
            if (ready.isNotEmpty()) {
                pushLateShots(ready, isFinal = false, sessionId = sessionId)
                for (s in ready) {
                    val p = s["path"] as? String ?: continue
                    val len = try {
                        File(p).length()
                    } catch (e: Exception) {
                        -1L
                    }
                    deliveredNow[p] = if (len > 0L) len else -1L
                }
                Log.i(TAG, "session immediate batch: ${ready.size} file(s)")
            }
        }

        // ② 文件系统轮询到「写完」—— 不依赖媒体库索引，按返回即开始。
        //
        // 「用户到底拍没拍」决定空窗口等多久：媒体库已经看到新图 → 拍了；
        // 媒体库一张都没有但**在相机里待了≥2.5 秒** → 大概率也拍了（索引
        // 慢而已，拍一张再怎么快也要 1~2 秒）。两者都没有才按「没拍」短等。
        val dwellMs = System.currentTimeMillis() - sessionStartMs
        val likelyShot = storeShots.isNotEmpty() || dwellMs >= SHOOT_DWELL_MS
        diag.add("停留 ${dwellMs}ms")
        val fsHits = collectByFilesystem(
            sessionStartMs = sessionStartMs,
            dirs = dirs,
            hasStoreEvidence = likelyShot,
            stableRounds = if (progressive) FS_STABLE_ROUNDS else FS_FULL_STABLE_ROUNDS,
            diag = diag,
        )

        // ③ 媒体库后置再查一次：此刻索引大概率也齐了，能把 fs 项的 mtime
        //    换成真 DATE_TAKEN（排序与分组更准）。
        if (fsHits.isNotEmpty() || storeShots.isNotEmpty()) {
            val again = queryImagesAfter(baselineId)
            if (again.size > storeShots.size) {
                polls.add(again.size)
                storeShots = again
            }
        }

        val fsShots = fsHits.map {
            mapOf("path" to it.path, "dateTakenMs" to it.mtime)
        }
        // 媒体库这条也要验完整性：个别 ROM 会提前把 is_pending 置 0，
        // 或相机预分配大小后还在写 —— 半成品不能交首批，留给 sweep 再收。
        val usableStore = storeShots.filter { s ->
            val p = s["path"] as? String
            p != null && isCompleteImage(File(p))
        }
        val mergedAll = mergeShots(usableStore, fsShots)
        // ①.5 已交付的不再进第二批（sweep 的 delivered 也要带上它们，
        // 否则会被当成新文件重复推送、或大小不符触发多余修复）。
        val merged = mergedAll.filter { m ->
            val p = m["path"] as? String
            p == null || !deliveredNow.containsKey(p)
        }
        Log.i(
            TAG,
            "session collect done: mediaStore=${usableStore.size}/${storeShots.size} " +
                "fs=${fsShots.size} merged=${merged.size} immediate=${deliveredNow.size} " +
                "polls=$polls progressive=$progressive"
        )
        lastDiag = "媒体库 ${usableStore.size}/${storeShots.size} 张 / " +
            "文件系统 ${fsShots.size} 张 → 合并 ${merged.size} 张（已即时交付 " +
            "${deliveredNow.size} 张）；媒体库快照 $polls；${diag.joinToString("；")}"

        // ④ 渐进式：首批交回后，sweep 继续在后台盯晚到/写了一半的文件。
        //    delivered 记录「已交回 Dart 的路径 → 交回时的大小」，sweep
        //    据此识别新文件（不在表里）与变了大的文件（大小不符）。
        //
        // ⚠️ 2026-10-21：首批为空但「大概率拍了」（停留够久 / 媒体库有
        // 新图）时**也要**启动 sweep —— 否则快拍快退、文件还没落盘时，
        // Dart 会收到空首批并按 cancelled 静默收场，照片永远进不来。
        var sweepStarted = false
        if (progressive && (merged.isNotEmpty() || likelyShot)) {
            val delivered = LinkedHashMap<String, Long>()
            // 已即时交付的先入表（大小用当时读到的；-1 = 没读到，sweep
            // 后续看到完整大小会按 changed=true 推一次修复，无害）。
            delivered.putAll(deliveredNow)
            for (h in fsHits) {
                if (!delivered.containsKey(h.path)) delivered[h.path] = h.size
            }
            for (s in usableStore) {
                val p = s["path"] as? String ?: continue
                if (!delivered.containsKey(p)) {
                    // 媒体库有、首批没扫到磁盘的项：登记它的**实际大小**
                    // （能读到的话），否则 sweep 会把「首次在磁盘上看到」
                    // 误判成大小变化，对已入库照片做一次多余的重拷修复。
                    val len = try {
                        File(p).length()
                    } catch (e: Exception) {
                        -1L
                    }
                    delivered[p] = if (len > 0L) len else -1L
                }
            }
            // 首批也走推送（v0.24.12）：onActivityResult 已经立即回 Dart，
            // 这里把手里的第一批先推过去，再启动 sweep 继续盯晚到。
            if (deliverFirstBatch && merged.isNotEmpty()) {
                val payload = merged.map { m ->
                    mapOf(
                        "path" to m["path"],
                        "dateTakenMs" to m["dateTakenMs"],
                        "changed" to false,
                    )
                }
                pushLateShots(payload, isFinal = false, sessionId = sessionId)
            }
            startSweeper(baselineId, sessionStartMs, dirs, delivered, sessionId, likelyShot)
            sweepStarted = true
        } else if (progressive && deliverFirstBatch) {
            // 没拍/没候选：也必须给 Dart 一个收尾 —— 否则它会一直停在
            // collecting，状态与挂起标记都清不掉。
            // v0.24.16：带上 likely（Dart 据此判断要不要提示「没收到
            // 照片」）与 diag（关于面板的现场排障入口，此前正常路径恒空）。
            pushLateShots(
                emptyList(),
                isFinal = true,
                sessionId = sessionId,
                totalSeen = deliveredNow.size,
                likelyShot = likelyShot,
                diag = lastDiag,
            )
            clearPendingSession()
        }
        return CollectResult(merged, sweepStarted)
    }

    /**
     * 渐进式收图的兜底 sweep（v0.24.11）：首批交回后，相机可能还在写盘
     * （低端机 4~8MB 一张能写好几秒），或又有新文件落盘。
     *
     * 判据与首批同款（轮询到稳定），但盯的是**差异**：
     *   · 新出现的路径 → `changed=false`，Dart 当新照片补收；
     *   · 已交回路径大小变了 → `changed=true`，Dart 走修复（重拷 +
     *     重算指纹/缩略图）。这是渐进式唯一的数据风险闭环：万一首批
     *     交回时某张其实没写完，这里补救，而不是留一张截断的照片。
     *
     * 推送走 native→Dart 的 MethodChannel 反向调用（Dart 侧
     * [SystemCameraService] 注册了 handler）。收尾一定推一条
     * `final=true`（空列表也推）—— Dart 侧据此知道 sweep 结束、
     * 可以收 HUD；持久化会话上下文也在这里清（正常收完的标志）。
     */
    private fun startSweeper(
        baselineId: Long,
        sessionStartMs: Long,
        dirs: Set<String>,
        delivered: LinkedHashMap<String, Long>,
        sessionId: String,
        likelyShot: Boolean,
    ) {
        val myGen = sessionGen
        val seen = delivered.keys.toMutableSet()
        Thread {
            var sig = ""
            var stable = 0
            var waited = 0L
            var pushed = 0
            try {
                // ⚠️ 2026-10-21：sweep 不能"800ms 没变化就收工"。
                // 相机是在用户按返回之后才把最后 1~2 张写完盘的（低端机
                // 1~3s 很常见）；那段时间"没有新文件"是常态。现在：
                //  · 最短存活 FS_SWEEP_MIN_MS（先给相机写盘的时间）；
                //  · 连续 FS_SWEEP_STABLE_ROUNDS 轮（1.6s）无变化才收；
                //  · 有任何 0 字节/未写完文件时不计稳定；
                //  · 总上限 FS_SWEEP_MAX_MS，兜住异常情况。
                while (waited <= FS_SWEEP_MAX_MS) {
                    if (!sleepOrGiveUp(FS_POLL_MS)) break
                    waited += FS_POLL_MS
                    val all = scanCandidates(sessionStartMs, dirs)
                    // 看到的都算进 totalSeen：哪怕某张一直写不完，
                    // 收尾时也能用「相机 N 张 · 只存下 M 张」暴露出来，
                    // 而不是静默当它不存在。
                    for (h in all) seen.add(h.path)
                    val complete = ArrayList<FsHit>(all.size)
                    var writing = false
                    for (h in all) {
                        if (h.size <= 0L || !isCompleteImage(File(h.path))) {
                            writing = true
                            continue
                        }
                        complete.add(h)
                    }
                    val late = mutableListOf<Pair<FsHit, Boolean>>()
                    for (h in complete) {
                        val prev = delivered[h.path]
                        if (prev == null) {
                            delivered[h.path] = h.size
                            seen.add(h.path)
                            late.add(h to false)
                        } else if (prev != h.size) {
                            // 大小变了：要么是首批交早了（写一半），要么是
                            // 相机补写。两种都按「修复」推，Dart 重拷覆盖。
                            delivered[h.path] = h.size
                            seen.add(h.path)
                            late.add(h to true)
                        }
                    }
                    if (late.isNotEmpty()) {
                        // 一轮只查一次媒体库补真 DATE_TAKEN（逐个查是浪费）。
                        val storeDates = queryImagesAfter(baselineId)
                            .mapNotNull { s ->
                                val p = s["path"] as? String
                                val d = s["dateTakenMs"]
                                if (p != null && d is Long && d > 0L) p to d else null
                            }
                            .toMap()
                        val payload = late.map { (h, changed) ->
                            mapOf(
                                "path" to h.path,
                                "dateTakenMs" to (storeDates[h.path] ?: h.mtime),
                                "changed" to changed,
                            )
                        }
                        pushed += payload.size
                        pushLateShots(payload, isFinal = false, sessionId = sessionId)
                        stable = 0
                        sig = ""
                    } else {
                        val s = all.joinToString("|") { "${it.path}#${it.size}" }
                        if (s == sig && !writing) {
                            stable++
                        } else {
                            stable = 0
                        }
                        sig = s
                    }
                    if (waited >= FS_SWEEP_MIN_MS &&
                        stable >= FS_SWEEP_STABLE_ROUNDS
                    ) {
                        break
                    }
                }
            } finally {
                if (myGen == sessionGen) {
                    pushLateShots(
                        emptyList(),
                        isFinal = true,
                        sessionId = sessionId,
                        totalSeen = seen.size,
                        likelyShot = likelyShot,
                        diag = lastDiag,
                    )
                    clearPendingSession()
                    Log.i(
                        TAG,
                        "sweep done: pushed=$pushed seen=${seen.size} waited=${waited}ms"
                    )
                } else {
                    // 会话已被新场取代（用户在旧 sweep 窗口内又开了一场）。
                    // v0.24.16：**旧场也要推 final** —— Dart 自 v0.24.12 起
                    // 按 sessionId 分表，旧场的收尾只清旧场（结束旧场的
                    // capture_session、释放旧场的组保护、只清旧场的挂起
                    // 标记），不会再踩到新场。不推的话旧场永远收不了口：
                    // 批次不结束、组保护泄漏、挂起标记留着 —— 真机 10-22
                    // 反馈的「照片分成两组 / 收不齐」正是这个泄漏链。
                    // ⚠️ 唯独不能 clearPendingSession：SP 里此刻是**新场**
                    // 的恢复上下文（Dart 侧按 sessionId 比对也不会清错）。
                    pushLateShots(
                        emptyList(),
                        isFinal = true,
                        sessionId = sessionId,
                        totalSeen = seen.size,
                        likelyShot = likelyShot,
                        diag = lastDiag,
                    )
                    Log.i(
                        TAG,
                        "sweep superseded (gen $myGen != $sessionGen), " +
                            "old session finalized: pushed=$pushed seen=${seen.size}"
                    )
                }
            }
        }.start()
    }

    /**
     * native→Dart 推送晚到照片（v0.24.11 渐进式收图）。
     *
     * 走 MethodChannel 的反向调用（Dart 侧 handler 已注册）。
     *
     * ⚠️ [MethodChannel.invokeMethod] **必须在主线程调用**：它最终落到
     * `FlutterJNI.dispatchPlatformMessage`，第一行就是
     * `ensureRunningOnMainThread()` —— 非主线程直接抛 RuntimeException。
     * v0.24.12 真机事故（2026-10-21）：sweep/收图都跑在后台线程，直接
     * invoke 时**每一批推送（含首批与收尾 final）都在引擎的线程断言上
     * 抛掉**，被 catch 吞掉只剩一行 log —— Dart 侧永远停在 collecting，
     * 一张照片都进不来。这里统一 marshal 到主线程；`runOnUiThread` 走
     * 主线程 Looper 的 FIFO 队列，多批推送的先后顺序不会乱。
     */
    private fun pushLateShots(
        shots: List<Map<String, Any?>>,
        isFinal: Boolean,
        sessionId: String? = null,
        totalSeen: Int? = null,
        likelyShot: Boolean? = null,
        diag: String? = null,
    ) {
        val payload = mutableMapOf<String, Any?>(
            "shots" to shots,
            "final" to isFinal,
        )
        if (sessionId != null) payload["sessionId"] = sessionId
        if (totalSeen != null) payload["totalSeen"] = totalSeen
        if (likelyShot != null) payload["likely"] = likelyShot
        if (diag != null) payload["diag"] = diag
        activity.runOnUiThread {
            try {
                pushChannel.invokeMethod("sessionLateShots", payload)
            } catch (e: Exception) {
                // 推送失败（Dart 侧没接住 / engine 正在拆）—— 丢晚到批次。
                // 照片仍在相册里，用户可从「从相册导入」补收；持久化上下文
                // 由 finally 的 clearPendingSession 兜底清掉。
                Log.w(TAG, "push late shots failed: ${e.message}")
            }
        }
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
                )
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
            val sessionId = pendingSessionId
            pendingBaseline = -1L
            pendingSessionStartMs = 0L
            pendingDirs = emptySet()
            pendingSessionId = ""
            // ⚠️ 收图两路口径（v0.24.7 定稿，v0.24.11 渐进式）：
            //  ① 文件系统**轮询到稳定**（[collectByFilesystem]）：相机是
            //     在用户按返回之后才把最后一张写完盘的，「立刻返回」时
            //     文件还没写完 —— 只扫一次必然漏（老板 10-20 反馈「要等
            //     一下返回才能进 App」正是这个时间差）。判据=文件集合与
            //     各文件大小连续两轮不变；首批交回后 sweep 继续兜底。
            //  ② MediaStore 只作前置快查与后置补时刻（真 DATE_TAKEN
            //     优先于文件 mtime）。
            // ⚠️ 2026-10-21 v0.24.12：**立即回 Dart**，不在 MethodChannel
            // 上等收图。首批也改走 sweep 推送（deliverFirstBatch），
            // 用户按下返回就能操作页面；照片随后由 sessionLateShots
            // 陆续进来。sweeping=true 是契约：空首批 ≠ 没拍。
            result.success(
                mapOf(
                    "shots" to emptyList<Map<String, Any?>>(),
                    "diag" to "",
                    "sweeping" to true,
                    "sessionId" to sessionId,
                )
            )
            Thread {
                try {
                    collectNewImages(
                        baselineId = baseline,
                        sessionStartMs = sessionStartMs,
                        dirs = dirs,
                        progressive = true,
                        sessionId = sessionId,
                        deliverFirstBatch = true,
                    )
                } catch (e: Exception) {
                    // 收图线程异常必须自己收尾，否则 Dart 永远停在
                    // collecting（状态/挂起标记都清不掉）。
                    Log.e(TAG, "collect after return failed: ${e.message}")
                    pushLateShots(
                        emptyList(),
                        isFinal = true,
                        sessionId = sessionId,
                        totalSeen = 0,
                        // 异常路径大概率拍了（用户刚从相机回来）—— 让 UI
                        // 明说「没收到照片」，而不是静默。
                        likelyShot = true,
                        diag = "收图线程异常：${e.message}",
                    )
                    clearPendingSession()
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

        /// 会话上下文持久化的 SharedPreferences 文件名（v0.24.9）。
        private const val PENDING_SP = "syscam_pending"

        /// 相机目录历史并集的持久化文件（v0.24.11，与会话上下文分开 ——
        /// 会话上下文每次收完就清，目录并集要跨会话累积）。
        private const val DIRS_SP = "syscam_dirs"

        /// native→Dart 晚到推送的通道名（与 Dart 侧 [SystemCameraService] 同一个）。
        private const val SYSTEM_CAMERA_CHANNEL = "gtick/system_camera"

        /// 首查为空时的短确认窗口（ms）：区分「真没拍」与「索引还没来」。
        private val EMPTY_POLL_MS = longArrayOf(400L, 500L)

        /// 文件系统扫描的轮询间隔（ms）。v0.24.11：500→400，首批稳定窗口
        /// 从 1.5s 缩到 0.8s（sweep 兜底 + 修复闭环补上稳定性）。
        private const val FS_POLL_MS = 400L

        /// 渐进式首批的稳定轮数：连续这么多轮「集合 + 大小」不变即交回。
        /// v0.24.11 定 2（800ms）：ingest 尽早开搬是第一优先级，写一半的
        /// 风险由 sweep 的「大小变了 → 修复」闭环兜底。
        private const val FS_STABLE_ROUNDS = 2

        /// 完整口径（恢复路径）的稳定轮数：一次性交回，没人等首批显示，
        /// 稳一点更划算。
        private const val FS_FULL_STABLE_ROUNDS = 3

        /// sweep 连续这么多轮没有新文件/没有大小变化 = 收工。
        /// 2026-10-21：2→4（1.6s）。相机写最后一张常常要 1~3s，旧值
        /// 800ms 会在最后一张落盘前就退出。
        private const val FS_SWEEP_STABLE_ROUNDS = 4

        /// sweep 的最短存活时间：先给相机把最后几张写完盘的时间。
        /// 到点之前即使"没变化"也不收工（0 字节/未写完文件同样不计）。
        private const val FS_SWEEP_MIN_MS = 4000L

        /// sweep 的总上限。比首批的 15s 放宽 —— 它跑在后台，不挡人。
        private const val FS_SWEEP_MAX_MS = 30000L

        /// 非相机目录（小写）：历史目录并集可能把它们带进来，扫描时跳过。
        /// 只影响文件系统兜底；MediaStore 增量仍以相机写入为准。
        private val NON_CAMERA_DIR_NAMES = setOf(
            "screenshots", "weixin", "whatsapp", "telegram", "download",
            "thumbnails", ".thumbnails", "instagram", "messenger", "facebook",
            "snapchat", "line", "kakaotalk", "viber", "imo", "edited",
            "lightroom", "snapseed", "picsart", "collage",
        )

        /// 一个候选都没发现、且媒体库也没有新图时，等这么久就收场（ms）。
        /// 这种情况多半是用户进相机看了看没拍 —— 别让人干等。
        private const val FS_EMPTY_WAIT_MS = 2000L

        /// 一个候选都没发现，但**媒体库已查到新图**（用户确实拍了，只是
        /// 文件还没落盘 / 还没扫到）—— 给足写作窗口（v0.24.7 真机教训：
        /// 用户「拍完立刻返回」时最后一张可能几秒后才写完）。
        private const val FS_EMPTY_WAIT_WHILE_SHOOTING_MS = 8000L

        /// 文件系统轮询 / sweep 各自的总上限（ms）—— 低端机写多张大图
        /// 可能很慢，兜底用。
        private const val FS_MAX_WAIT_MS = 15000L

        /// 在相机里停留超过这么久，就认为「用户大概率拍了」（即便媒体库
        /// 还一张都没索引到，也只是索引慢）。用于决定文件系统空窗口长度。
        private const val SHOOT_DWELL_MS = 2500L

        /// 相册总量少于此值才全表扫目录（v0.24.11）；大相册只取最近
        /// [RECENT_DIRS_LIMIT] 张的父目录 + 历史并集 + 公共目录兜底。
        private const val FULL_SCAN_BELOW = 500

        /// 大相册取最近多少张的父目录作为相机落点候选。
        private const val RECENT_DIRS_LIMIT = 300

        /// 目录历史并集的上限（条）—— 只作扫描范围提示，不是收图判据。
        private const val MAX_PERSISTED_DIRS = 64
    }
}
