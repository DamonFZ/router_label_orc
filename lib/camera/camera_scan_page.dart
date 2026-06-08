import 'dart:io';
import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:image/image.dart' as img;
import 'ocr_parser.dart';
import 'scan_frame_painter.dart';

class CameraScanPage extends StatefulWidget {
  const CameraScanPage({super.key});

  @override
  State<CameraScanPage> createState() => _CameraScanPageState();
}

/// Structured data extracted from OCR (wraps OcrParser output)
class ScanResult {
  final Map<String, String> _raw;

  ScanResult._(this._raw);

  /// Factory: parse OCR text via OcrParser
  factory ScanResult.fromText(String text) {
    final parsed = OcrParser.parseRouterData(text);
    return ScanResult._(parsed);
  }

  String? get mac => _raw['MAC'];
  String? get ponSn => _raw['PON_SN'];
  String? get sn => _raw['SN'];
  String? get model => _raw['Model'];
  String? get productionDate => _raw['Date'];

  /// 触发条件：匹配到任意 1 个及以上字段即可
  static const _triggerThreshold = 1;
  bool get isTrigger => matchCount >= _triggerThreshold;

  int get matchCount {
    int count = 0;
    if (mac != null) count++;
    if (ponSn != null) count++;
    if (sn != null) count++;
    if (model != null) count++;
    if (productionDate != null) count++;
    return count;
  }

  /// 展示顺序：型号, SN, PON SN, MAC, 生产日期
  static const _orderedKeys = ['Model', 'SN', 'PON_SN', 'MAC', 'Date'];
  static const _fieldLabels = ['型号', 'SN', 'PON SN', 'MAC', '生产日期'];

  String? getFieldByIndex(int index) {
    if (index < 0 || index >= _orderedKeys.length) return null;
    return _raw[_orderedKeys[index]];
  }

  int get fieldCount => _orderedKeys.length;
  String getFieldLabel(int index) => _fieldLabels[index];
}

/// 裁剪参数，用于 compute 后台线程（必须可序列化）
/// 包含屏幕 UI 坐标到物理照片坐标的映射信息
class _CropParams {
  final String imagePath;
  final double screenW;
  final double screenH;
  final double scanW;
  final double scanH;

  _CropParams({
    required this.imagePath,
    required this.screenW,
    required this.screenH,
    required this.scanW,
    required this.scanH,
  });
}

/// 后台裁剪：Screen UI Coordinates → Physical Image Coordinates 智能坐标轴自适应
/// 使用 compute 调用，必须为顶级静态同步函数
String _cropImageInBackground(_CropParams params) {
  final bytes = File(params.imagePath).readAsBytesSync();
  var image = img.decodeImage(bytes);
  if (image == null) throw Exception('Failed to decode image');

  // 尝试纠正方向（成功或失败均不影响后续的自适应算法）
  image = img.bakeOrientation(image);

  // 1. 智能侦测坐标系是否发生 90 度错位
  bool isScreenPortrait = params.screenW < params.screenH;
  bool isImagePortrait = image.width < image.height;
  bool isSideways = isScreenPortrait != isImagePortrait;

  double scale;
  int cropW;
  int cropH;

  if (isSideways) {
    // 坐标系错位：UI 的 Width 映射到图像的 Height，UI 的 Height 映射到图像的 Width
    scale = math.max(params.screenW / image.height, params.screenH / image.width);

    // 因为图像是躺着的，所以要在物理图像上切出 UI 上的宽，对应的是物理高度
    cropW = (params.scanH / scale).round();
    cropH = (params.scanW / scale).round();
  } else {
    // 坐标系正常对齐
    scale = math.max(params.screenW / image.width, params.screenH / image.height);
    cropW = (params.scanW / scale).round();
    cropH = (params.scanH / scale).round();
  }

  // 边界安全检查
  cropW = math.min(cropW, image.width);
  cropH = math.min(cropH, image.height);

  // 计算居中坐标
  int startX = ((image.width - cropW) / 2).round();
  int startY = ((image.height - cropH) / 2).round();
  startX = math.max(0, startX);
  startY = math.max(0, startY);

  // 执行裁剪
  final cropped = img.copyCrop(
    image,
    x: startX,
    y: startY,
    width: cropW,
    height: cropH,
  );

  // 保存为临时文件
  final tempDir = Directory.systemTemp;
  final tempFile = File('${tempDir.path}/ocr_crop_${DateTime.now().millisecondsSinceEpoch}.jpg');

  // 必须保留原始 EXIF 写入，以便 Flutter 的 Image.file 能够像预览流一样正确旋转它
  tempFile.writeAsBytesSync(img.encodeJpg(cropped, quality: 95));

  return tempFile.path;
}

class _CameraScanPageState extends State<CameraScanPage> {
  CameraController? _controller;
  Future<void>? _initializeControllerFuture;

  final TextRecognizer _textRecognizer =
      TextRecognizer(script: TextRecognitionScript.latin);

  // --- State machine ---
  bool _isProcessing = false;
  bool _showConfirmDialog = false;
  XFile? _capturedImage;
  ScanResult? _finalResult;

  // 扫描框模式切换
  bool _isWideMode = true; // 默认宽幅 21:9

  final _scaffoldKey = GlobalKey<ScaffoldMessengerState>();

  @override
  void initState() {
    super.initState();
    _initCamera();
  }

  @override
  void dispose() {
    _controller?.dispose();
    _textRecognizer.close();
    super.dispose();
  }

  Future<void> _initCamera() async {
    final cameras = await availableCameras();
    final rearCamera = cameras.firstWhere(
      (c) => c.lensDirection == CameraLensDirection.back,
      orElse: () => cameras.first,
    );

    _controller = CameraController(
      rearCamera,
      ResolutionPreset.high,
      enableAudio: false,
    );

    _initializeControllerFuture = _controller!.initialize().then((_) {
      if (!mounted) return;
      _controller!.setFlashMode(FlashMode.off);
      setState(() {});
    }).catchError((error) {
      debugPrint('Camera initialization failed: $error');
    });
  }

  /// 拍照 + ROI 裁剪 + OCR 识别主流程
  Future<void> _captureAndRecognize() async {
    if (_isProcessing || _controller == null || !_controller!.value.isInitialized) return;

    // 新增：动态计算当前的屏幕尺寸和 UI 取景框尺寸
    final screenW = MediaQuery.of(context).size.width;
    final screenH = MediaQuery.of(context).size.height;
    final double scanW = _isWideMode ? screenW * 0.90 : screenW * 0.80;
    final double scanH = _isWideMode ? scanW * (9 / 21) : scanW * (3 / 4);

    setState(() {
      _isProcessing = true;
    });

    try {
      // 1. 触控对焦
      await _controller!.setFocusMode(FocusMode.auto);
      await Future.delayed(const Duration(milliseconds: 500));

      // 2. 高清拍照
      final XFile image = await _controller!.takePicture();

      // 3. 后台裁剪（传入绝对坐标体系）
      final croppedPath = await compute(_cropImageInBackground, _CropParams(
        imagePath: image.path,
        screenW: screenW,
        screenH: screenH,
        scanW: scanW,
        scanH: scanH,
      ));

      // 4. 主线程 OCR 识别（ML Kit 依赖 platform channel，必须在主线程）
      final inputImage = InputImage.fromFilePath(croppedPath);
      final recognizedText = await _textRecognizer.processImage(inputImage);

      // 【修复 2】千万别删！把原文件保留下来给 UI 展示，所见即所得。
      // 清理临时文件
      // try {
      //   await File(croppedPath).delete();
      // } catch (_) {}

      if (!mounted) return;

      final result = ScanResult.fromText(recognizedText.text);

      // 5. 判定
      if (result.isTrigger) {
        _capturedImage = image;
        _finalResult = result;
        await _controller!.pausePreview();

        if (mounted) {
          setState(() {
            _showConfirmDialog = true;
            _isProcessing = false;
          });
        }
      } else {
        if (mounted) {
          setState(() {
            _isProcessing = false;
          });
          _scaffoldKey.currentState?.showSnackBar(
            const SnackBar(
              content: Text('未能识别到有效标签信息，请对准后重试'),
              duration: Duration(seconds: 2),
            ),
          );
        }
      }
    } catch (e) {
      debugPrint('Capture/OCR error: $e');
      if (mounted) {
        setState(() {
          _isProcessing = false;
        });
        _scaffoldKey.currentState?.showSnackBar(
          SnackBar(content: Text('识别失败：$e')),
        );
      }
    }
  }

  /// 重试：清空数据 -> 恢复预览
  Future<void> _retryScan() async {
    _capturedImage = null;
    _finalResult = null;
    _showConfirmDialog = false;
    _isProcessing = false;

    try {
      await _controller?.resumePreview();
    } catch (e) {
      debugPrint('Failed to resume preview: $e');
    }

    if (mounted) {
      setState(() {});
    }
  }

  /// 确认：打印数据，提示用户
  void _confirmResult() {
    debugPrint('=== 确认识别结果 ===');
    debugPrint('型号: ${_finalResult?.model ?? "未识别"}');
    debugPrint('SN: ${_finalResult?.sn ?? "未识别"}');
    debugPrint('PON SN: ${_finalResult?.ponSn ?? "未识别"}');
    debugPrint('MAC: ${_finalResult?.mac ?? "未识别"}');
    debugPrint('生产日期: ${_finalResult?.productionDate ?? "未识别"}');
    debugPrint('图片路径: ${_capturedImage?.path ?? "无"}');
    debugPrint('====================');

    _scaffoldKey.currentState?.showSnackBar(
      const SnackBar(
        content: Text('准备请求数据库...'),
        duration: Duration(seconds: 2),
      ),
    );

    // TODO: 后续在此处调用数据库 API
  }

  @override
  Widget build(BuildContext context) {
    return ScaffoldMessenger(
      key: _scaffoldKey,
      child: Scaffold(
        body: FutureBuilder<void>(
          future: _initializeControllerFuture,
          builder: (context, snapshot) {
            if (snapshot.connectionState == ConnectionState.done &&
                _controller != null &&
                _controller!.value.isInitialized) {
              return OrientationBuilder(
                builder: (context, orientation) {
                  final portrait = orientation == Orientation.portrait;
                  final width = MediaQuery.of(context).size.width;
                  final height = MediaQuery.of(context).size.height;

                  // 根据 isWideMode 动态计算扫描框尺寸
                  final double scanW, scanH;
                  final String modeLabel;
                  if (_isWideMode) {
                    // 宽幅 21:9 — 框宽度 = 屏幕宽度 90%，高度 = 宽度 × (9/21)
                    scanW = width * 0.90;
                    scanH = scanW * (9 / 21);
                    modeLabel = '方块模式';
                  } else {
                    // 方块 4:3 — 框宽度 = 屏幕宽度 80%，高度 = 宽度 × (3/4)
                    scanW = width * 0.80;
                    scanH = scanW * (3 / 4);
                    modeLabel = '宽幅模式';
                  }

                  final scanRect = Rect.fromCenter(
                    center: Offset(width / 2, height / 2),
                    width: scanW,
                    height: scanH,
                  );

                  return Stack(
                    children: [
                      // Full-screen camera preview
                      Positioned.fill(child: CameraPreview(_controller!)),

                      // Scan frame overlay
                      CustomPaint(
                        painter: ScanFramePainter(scanRect: scanRect),
                        size: Size(width, height),
                      ),

                      // Controls bar: shutter + mode toggle (bottom)
                      Positioned(
                        bottom: portrait ? 40 : 20,
                        left: 0,
                        right: 0,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            // Mode toggle button (left side)
                            OutlinedButton(
                              onPressed: _isProcessing
                                  ? null
                                  : () => setState(() => _isWideMode = !_isWideMode),
                              style: OutlinedButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 12, vertical: 8),
                                side: BorderSide(
                                  color: _isWideMode
                                      ? Colors.green
                                      : Colors.blueAccent,
                                  width: 2,
                                ),
                                backgroundColor: Colors.black26,
                              ),
                              child: Text(
                                modeLabel,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            const SizedBox(width: 24),

                            // Shutter button (center)
                            GestureDetector(
                              onTap: _isProcessing ? null : _captureAndRecognize,
                              child: Container(
                                width: 72,
                                height: 72,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: _isProcessing
                                      ? Colors.grey
                                      : Colors.white,
                                  border: Border.all(
                                    color: _isProcessing
                                        ? Colors.grey.shade400
                                        : Colors.green,
                                    width: 4,
                                  ),
                                  boxShadow: [
                                    BoxShadow(
                                      color: Colors.black.withValues(alpha: 0.3),
                                      blurRadius: 8,
                                      spreadRadius: 2,
                                    ),
                                  ],
                                ),
                                child: Icon(
                                  Icons.camera_alt,
                                  size: 36,
                                  color: _isProcessing
                                      ? Colors.white
                                      : Colors.green.shade700,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),

                      // Loading overlay
                      if (_isProcessing)
                        Container(
                          color: Colors.black54,
                          child: const Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                CircularProgressIndicator(
                                  color: Colors.white,
                                  strokeWidth: 3,
                                ),
                                SizedBox(height: 16),
                                Text(
                                  '识别中...',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 16,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),

                      // Confirm panel
                      if (_showConfirmDialog) _buildConfirmPanel(),
                    ],
                  );
                },
              );
            }

            return const Center(child: CircularProgressIndicator());
          },
        ),
      ),
    );
  }

  Widget _buildConfirmPanel() {
    final isPortrait = MediaQuery.of(context).orientation == Orientation.portrait;

    return Positioned.fill(
      child: Container(
        color: Colors.black54,
        child: Align(
          alignment: Alignment.bottomCenter,
          child: Container(
            decoration: const BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
            ),
            padding: const EdgeInsets.fromLTRB(20, 24, 20, 16),
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(context).size.height * 0.6,
              maxWidth: isPortrait
                  ? double.infinity
                  : MediaQuery.of(context).size.width * 0.6,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Title
                const Center(
                  child: Text(
                    '识别成功',
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                if (_capturedImage != null) const SizedBox(height: 12),

                // Thumbnail
                if (_capturedImage != null)
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: Image.file(
                      File(_capturedImage!.path),
                      // 【修复 4】取消固定高度和 BoxFit.cover！
                      // 改为 contain，让真实比例的裁剪图完整显示出来
                      fit: BoxFit.contain, 
                      height: isPortrait ? 180 : 140, // 放宽一点高度，容纳大方块
                      width: double.infinity,
                    ),
                  ),
                if (_capturedImage != null) const SizedBox(height: 12),

                // Scrollable data area
                Expanded(
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: _buildFieldRows(),
                    ),
                  ),
                ),

                const SizedBox(height: 12),

                // Buttons — fixed at bottom
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _isProcessing ? null : _retryScan,
                        icon: const Icon(Icons.refresh),
                        label: const Text('重试'),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 14),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _isProcessing ? null : _confirmResult,
                        icon: const Icon(Icons.check),
                        label: const Text('确认'),
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 14),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _buildFieldRows() {
    final result = _finalResult;
    if (result == null) return [];

    final rows = <Widget>[];
    for (int i = 0; i < result.fieldCount; i++) {
      final value = result.getFieldByIndex(i);
      final label = result.getFieldLabel(i);
      final displayValue = value != null ? '$value  (已识别)' : '未识别';
      final color = value != null ? Colors.green : Colors.grey;
      final fontWeight = value != null ? FontWeight.w600 : null;
      rows.add(Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 80,
              child: Text(
                label,
                style: const TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 13,
                ),
              ),
            ),
            Expanded(
              child: Text(
                displayValue,
                style: TextStyle(
                  fontSize: 13,
                  color: color,
                  fontWeight: fontWeight,
                ),
              ),
            ),
          ],
        ),
      ));
    }
    return rows;
  }
}
