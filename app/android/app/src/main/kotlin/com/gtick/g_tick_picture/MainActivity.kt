package com.gtick.g_tick_picture

import com.gtick.g_tick_picture.gallery.GalleryBridge
import com.gtick.g_tick_picture.perf.PerfBridge
import com.gtick.g_tick_picture.ppocr.PpOcrBridge
import com.gtick.g_tick_picture.sensor.SensorBridge
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * 主 Activity。
 *
 * P4 诉求 4：挂上 PP-OCRv6 的 MethodChannel（`gtick/ppocr`）。
 *
 * ⚠️ 为什么在这里挂而不是写成一个 Flutter 插件：
 *   插件要单独一个 package + pubspec + 构建约定，为了一个通道
 *   不值当。引擎本身**不依赖 Flutter**（纯 Kotlin + ONNX Runtime），
 *   挂在 Activity 上反而更简单、更容易在原生侧单独调试。
 *
 * 生命周期：通道跟随 engine 生死，所以 close 挂 [cleanUpFlutterEngine]。
 * 不释放的话，ONNX session 持有的 native 内存会一直留在进程里 ——
 * 这正是 R1b「连续 8 小时内存不增长」要防的东西。
 */
class MainActivity : FlutterActivity() {

    private var ocrBridge: PpOcrBridge? = null
    private var galleryBridge: GalleryBridge? = null
    private var perfBridge: PerfBridge? = null
    private var sensorBridge: SensorBridge? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val ocr = PpOcrBridge(applicationContext)
        ocrBridge = ocr
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, OCR_CHANNEL)
            .setMethodCallHandler(ocr)

        // 「拍照同时存入手机相册」—— 两个桥挂在同一个 engine 上，
        // 生命周期一致，一起在 cleanUpFlutterEngine 里收摊。
        val gallery = GalleryBridge(applicationContext)
        galleryBridge = gallery
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, GALLERY_CHANNEL)
            .setMethodCallHandler(gallery)

        // 性能：设备分级 + 原生缩略图解码（2026-09-29 全 App 性能排查）。
        val perf = PerfBridge(applicationContext)
        perfBridge = perf
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PERF_CHANNEL)
            .setMethodCallHandler(perf)

        // 手抖检测（加速度计）。与上面三个桥同生命周期：
        // 不 stop 的话监听器会一直挂在进程里，一天下来是实打实的耗电。
        val sensor = SensorBridge(applicationContext)
        sensorBridge = sensor
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SENSOR_CHANNEL)
            .setMethodCallHandler(sensor)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        ocrBridge?.shutdown()
        ocrBridge = null
        galleryBridge?.shutdown()
        galleryBridge = null
        perfBridge?.shutdown()
        perfBridge = null
        sensorBridge?.shutdown()
        sensorBridge = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private companion object {
        const val OCR_CHANNEL = "gtick/ppocr"
        const val GALLERY_CHANNEL = "gtick/gallery"
        const val PERF_CHANNEL = "gtick/perf"
        const val SENSOR_CHANNEL = "gtick/sensors"
    }
}
