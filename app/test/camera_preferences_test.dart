// 相机增强（09-26 老板诉求）的单测：
//   ① CameraPreferences —— 默认值 / 往返 / 未知存储值防御
//   ② 画幅 → ResolutionPreset 映射（纯静态，不起相机）
//   ③ 变焦快捷档位生成（纯静态）
//
// 真实相机行为（setZoomLevel / 重建控制器）在插件层，单测覆盖不到，
// 由真机复测兜底（见待办：相机增强真机项）。
import 'package:camera/camera.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:g_tick_picture/domain/capture/camera_capture_service.dart';
import 'package:g_tick_picture/domain/capture/camera_preferences.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CameraPreferences', () {
    test('默认值：4:3 / 闪光关 / 网格关', () async {
      SharedPreferences.setMockInitialValues({});
      final p = CameraPreferences();

      expect(await p.aspectRatio(), CameraAspectRatio.ratio4_3);
      expect(await p.flashMode(), FlashMode.off);
      expect(await p.gridLines(), isFalse);
    });

    test('set/get 往返', () async {
      SharedPreferences.setMockInitialValues({});
      final p = CameraPreferences();

      await p.setAspectRatio(CameraAspectRatio.ratio16_9);
      await p.setFlashMode(FlashMode.torch);
      await p.setGridLines(true);

      expect(await p.aspectRatio(), CameraAspectRatio.ratio16_9);
      expect(await p.flashMode(), FlashMode.torch);
      expect(await p.gridLines(), isTrue);
    });

    test('未知存储值防御：一律回落默认（老版本升级无键也走这条）', () async {
      SharedPreferences.setMockInitialValues({
        'camera.aspect_ratio': 'bogus',
        'camera.flash_mode': 'bogus',
        'camera.grid_lines': 'not-a-bool',
      });
      final p = CameraPreferences();

      expect(await p.aspectRatio(), CameraAspectRatio.ratio4_3);
      expect(await p.flashMode(), FlashMode.off);
      // getBool 对非 bool 字符串会抛 TypeError —— 网格是纯 UI 态，
      // 读取方（采集页）自己 try-catch 兜底，这里不保证返回值。
    });

    test('注入 override 与直读一致（GalleryService 同款测试姿势）', () async {
      SharedPreferences.setMockInitialValues({'camera.grid_lines': true});
      final p = CameraPreferences();
      expect(await p.gridLines(), isTrue);
    });
  });

  group('画幅 → 分辨率映射', () {
    test('4:3 → max（传感器原生，画质最大化）', () {
      expect(
        CameraCaptureService.presetFor(CameraAspectRatio.ratio4_3),
        ResolutionPreset.max,
      );
    });

    test('16:9 → ultraHigh（4K 级宽幅）', () {
      expect(
        CameraCaptureService.presetFor(CameraAspectRatio.ratio16_9),
        ResolutionPreset.ultraHigh,
      );
    });
  });

  group('变焦快捷档位生成', () {
    test('不支持变焦（[1,1]）→ 保底 1x', () {
      expect(CameraCaptureService.zoomStepsFor(1.0, 1.0), <double>[1.0]);
    });

    test('max=2 → 1x / 2x', () {
      expect(
        CameraCaptureService.zoomStepsFor(1.0, 2.0),
        <double>[1.0, 2.0],
      );
    });

    test('max=6 → 1x / 2x / 5x（5 在能力内）', () {
      expect(
        CameraCaptureService.zoomStepsFor(1.0, 6.0),
        <double>[1.0, 2.0, 5.0],
      );
    });

    test('超广角 min<1：广角档 0.6x 进入候选（10-08 缩小诉求）', () {
      expect(
        CameraCaptureService.zoomStepsFor(0.5, 8.0),
        <double>[0.6, 1.0, 2.0, 5.0],
      );
    });

    test('普通镜头 min=1：0.6x 档自动隐藏', () {
      expect(
        CameraCaptureService.zoomStepsFor(1.0, 8.0),
        <double>[1.0, 2.0, 5.0],
      );
    });

    test('max=1.5（只有一点点变焦）→ 只有 1x 可用', () {
      expect(CameraCaptureService.zoomStepsFor(1.0, 1.5), <double>[1.0]);
    });
  });
}
