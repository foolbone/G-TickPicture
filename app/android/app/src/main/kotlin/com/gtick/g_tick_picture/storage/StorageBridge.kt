package com.gtick.g_tick_picture.storage

import android.content.Context
import android.os.StatFs
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 原生可用空间查询。
 *
 * Flutter/Dart 标准库拿不到 Android 的可用字节，旧磁盘空间插件又与本项目
 * SDK 不兼容。这里直接对 App 私有文件所在分区调用 StatFs，仅返回数量，
 * 不触碰任何照片或文件。
 */
class StorageBridge(context: Context) : MethodChannel.MethodCallHandler {
    private val appContext = context.applicationContext

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "usableBytes" -> {
                try {
                    val stat = StatFs(appContext.filesDir.absolutePath)
                    result.success(stat.availableBytes)
                } catch (e: Exception) {
                    // 空间查询失败等于“未知”，不是“空间不足”。
                    result.error("SPACE_UNAVAILABLE", e.message, null)
                }
            }
            else -> result.notImplemented()
        }
    }
}
