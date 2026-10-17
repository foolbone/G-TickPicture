package com.gtick.g_tick_picture.camera

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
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
        val intent = Intent(MediaStore.INTENT_ACTION_STILL_IMAGE_CAMERA)
        try {
            activity.startActivityForResult(intent, REQUEST_SESSION_CODE)
        } catch (e: ActivityNotFoundException) {
            pendingResult = null
            pendingBaseline = -1L
            result.error("NO_CAMERA_APP", "no app can handle still image camera intent", null)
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
     */
    private fun collectNewImages(baselineId: Long): List<Map<String, Any?>> {
        var shots = queryImagesAfter(baselineId)
        if (shots.isEmpty()) {
            for (delayMs in EMPTY_POLL_MS) {
                if (!sleepOrGiveUp(delayMs)) return shots
                val now = queryImagesAfter(baselineId)
                if (now.isNotEmpty()) {
                    shots = now
                    break
                }
            }
            Log.i(TAG, "session collect: nothing new after short window")
            return shots
        }
        var stable = 0
        var waited = 0L
        for (delayMs in COLLECT_POLL_MS) {
            if (!sleepOrGiveUp(delayMs)) break
            waited += delayMs
            val now = queryImagesAfter(baselineId)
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
                return shots
            }
        }
        Log.i(TAG, "session collect done: ${shots.size} shots after ${waited}ms")
        return shots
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
            pendingBaseline = -1L
            // ⚠️ 媒体库是**逐张**索引的（2026-10-15 v0.24.4 出局、v0.24.5
            // 重写）：用户按返回的瞬间，MediaStore 里往往只有最先那一张，
            // 其余还在索引路上。查一次就交卷 → 「拍 3 张只存 1 张」。
            // 现在后台线程**轮询到「收不动了」为止**（见
            // [collectNewImages]：空→短窗口、非空→收集窗口 + 提前收工），
            // 查完回 UI 线程完成 Result（UI 线程 sleep 会 ANR）。
            // 收完仍为空 = 用户真的一张没拍就返回了 —— 空列表交回，
            // Dart 侧 cancelled 静默收场（反悔不是错误，不报错）。
            Thread {
                val shots = collectNewImages(baseline)
                activity.runOnUiThread { result.success(mapOf("shots" to shots)) }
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
