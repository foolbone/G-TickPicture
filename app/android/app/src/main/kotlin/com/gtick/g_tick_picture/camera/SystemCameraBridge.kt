package com.gtick.g_tick_picture.camera

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.provider.MediaStore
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
        if (requestCode != REQUEST_CODE) return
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
    }

    private companion object {
        /// 取个高位值，避开 Flutter 插件注册表的 requestCode 区间。
        const val REQUEST_CODE = 0x5C01
    }
}
