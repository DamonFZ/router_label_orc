import 'dart:io';
import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:image/image.dart' as img;
import 'scan_frame_painter.dart';

class CameraScanPage extends StatefulWidget {
  const CameraScanPage({super.key});

  @override
  State<CameraScanPage> createState() => _CameraScanPageState();
}

/// Structured data extracted from OCR
class ScanResult {
  String? mac;
  String? ponSn;
  String? sn;
  String? model;
  String? productionDate;

  /// 触发条件：匹配到任意 1 个及以上字段即可（高清照片，阈值设为 1）
  static const _triggerThreshold = 1;
  bool get isTrigger => matchCount >= _triggerThreshold;

  /// 成功匹配的字段数量
  int get matchCount {
    int count = 0;
    if (mac != null) count++;
    if (ponSn != null) count++;
    if (sn != null) count++;
    if (model != null) count++;
    if (productionDate != null) count++;
    return count;
  }

  String? getFieldByIndex(int index) {
    switch (index) {
      case 0:
        return model;
      case 1:
        return sn;
      case 2:
        return ponSn;
      case 3:
        return mac;
      case 4:
        return productionDate;
      default:
        return null;
    }
  }

  @override
  bool operator ==(Object other) {
    if (other is! ScanResult) return false;
    return mac == other.mac &&
        ponSn == other.ponSn &&
        sn == other.sn &&
        model == other.model &&
        productionDate == other.productionDate;
  }

  @override
  int get hashCode => Object.hash(
        mac ?? '',
        ponSn ?? '',
        sn ?? '',
        model ?? '',
        productionDate ?? '',
      );
}

/// 裁剪参数，用于 compute 后台线程（必须可序列化）
class _CropParams {
  final String imagePath;
  final double scanRectRatioX;
  final double scanRectRatioY;
  final double scanRectRatioW;
  final double scanRectRatioH;
  final bool isPortrait;

  _CropParams({
    required this.imagePath,
    required this.scanRectRatioX,
    required this.scanRectRatioY,
    required this.scanRectRatioW,
    required this.scanRectRatioH,
    required this.isPortrait,
  });
}

/// 后台裁剪：将拍照图像按 UI 扫描框比例裁剪出 ROI 区域
/// 使用 compute 调用，必须为顶级静态同步函数
String _cropImageInBackground(_CropParams params) {
  final bytes = File(params.imagePath).readAsBytesSync();
  final originalImage = img.decodeImage(bytes);
  if (originalImage == null) throw Exception('Failed to decode image');

  final imgWidth = originalImage.width;
  final imgHeight = originalImage.height;

  // 根据 UI 扫描框比例计算裁剪坐标
  final x = (params.scanRectRatioX * imgWidth).round();
  final y = (params.scanRectRatioY * imgHeight).round();
  final w = (params.scanRectRatioW * imgWidth).round();
  final h = (params.scanRectRatioH * imgHeight).round();

  // 边界保护
  final startX = math.max(0, x);
  final startY = math.max(0, y);
  final cropW = math.min(w, imgWidth - startX);
  final cropH = math.min(h, imgHeight - startY);

  final cropped = img.copyCrop(originalImage,
      x: startX, y: startY, width: cropW, height: cropH);

  // 保存为临时文件
  final tempDir = Directory.systemTemp;
  final tempFile = File('${tempDir.path}/ocr_crop_${DateTime.now().millisecondsSinceEpoch}.jpg');
  tempFile.writeAsBytesSync(img.encodeJpg(cropped, quality: 95));

  return tempFile.path;
}

class _CameraScanPageState extends State<CameraScanPage> {
  CameraController? _controller;
  Future<void>? _initializeControllerFuture;

  final TextRecognizer _textRecognizer =
      TextRecognizer(script: TextRecognitionScript.latin);

  // --- Regex patterns (case-insensitive) ---
  final _macRegex = RegExp(r'([0-9A-F]{2}[:-]){5}[0-9A-F]{2}', caseSensitive: false);
  final _ponSnRegex = RegExp(r'(?:XG-PON|GPON|PON)?\s*SN[\s:：.,]*([A-Z0-9]{12,16})', caseSensitive: false);
  final _normalSnRegex = RegExp(r'\b(?:SN|S/N)[\s:：.,]*([A-Z0-9]{10,20})\b', caseSensitive: false);
  final _productionDateRegex = RegExp(r'20[1-3]\d[-/.]?(?:0[1-9]|1[0-2])[-/.]?(?:0[1-9]|[12]\d|3[01])');
  // 强制排除纯数字，型号必须包含字母
  final _modelRegex = RegExp(r'(?![0-9]+$)([A-Z0-9\-+/]{5,20})', caseSensitive: false);

  // --- State machine ---
  bool _isProcessing = false;
  bool _showConfirmDialog = false;
  XFile? _capturedImage;
  ScanResult? _finalResult;

  // UI 扫描框比例（在 build 中计算，传给拍照裁剪逻辑）
  double? _scanRatioX, _scanRatioY, _scanRatioW, _scanRatioH;
  bool? _isPortrait;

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

    // 确保 UI 扫描框比例已计算
    if (_scanRatioX == null || _scanRatioY == null) return;

    setState(() {
      _isProcessing = true;
    });

    try {
      // 1. 触控对焦
      await _controller!.setFocusMode(FocusMode.auto);
      await Future.delayed(const Duration(milliseconds: 500));

      // 2. 高清拍照
      final XFile image = await _controller!.takePicture();

      // 3. 后台裁剪（compute 中执行图像解码和裁剪，不阻塞 UI）
      final croppedPath = await compute(_cropImageInBackground, _CropParams(
        imagePath: image.path,
        scanRectRatioX: _scanRatioX!,
        scanRectRatioY: _scanRatioY!,
        scanRectRatioW: _scanRatioW!,
        scanRectRatioH: _scanRatioH!,
        isPortrait: _isPortrait ?? true,
      ));

      // 4. 主线程 OCR 识别（ML Kit 依赖 platform channel，必须在主线程）
      final inputImage = InputImage.fromFilePath(croppedPath);
      final recognizedText = await _textRecognizer.processImage(inputImage);

      // 清理临时文件
      try {
        await File(croppedPath).delete();
      } catch (_) {}

      if (!mounted) return;

      final result = _extractData(recognizedText.text);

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

  ScanResult _extractData(String text) {
    final result = ScanResult();
    final usedStrings = <String>{};

    // 1. MAC address
    for (final match in _macRegex.allMatches(text)) {
      final value = match.group(0)?.toUpperCase();
      if (value != null && value.isNotEmpty) {
        result.mac = value;
        usedStrings.add(value);
        usedStrings.add(value.replaceAll(RegExp(r'[:-]'), ''));
        break;
      }
    }

    // 2. PON SN (must match first, capture group 1)
    final ponMatch = _ponSnRegex.firstMatch(text);
    if (ponMatch != null) {
      final value = ponMatch.group(1)?.toUpperCase();
      if (value != null && value.isNotEmpty) {
        result.ponSn = value;
        usedStrings.add(value);
        text = text.replaceAll(RegExp(RegExp.escape(ponMatch.group(0)!), caseSensitive: false), '');
      }
    }

    // 3. Normal SN (after PON SN removal, capture group 1)
    final snMatch = _normalSnRegex.firstMatch(text);
    if (snMatch != null) {
      final value = snMatch.group(1)?.toUpperCase();
      if (value != null && value.isNotEmpty) {
        result.sn = value;
        usedStrings.add(value);
      }
    }

    // 4. Production date
    final dateMatch = _productionDateRegex.firstMatch(text);
    if (dateMatch != null) {
      final value = dateMatch.group(0);
      if (value != null && value.isNotEmpty) {
        result.productionDate = value;
        usedStrings.add(value);
      }
    }

    // 5. Model — scan all text, exclude already-identified strings
    for (final match in _modelRegex.allMatches(text)) {
      final candidate = match.group(1);
      if (candidate == null) continue;
      final upper = candidate.toUpperCase();
      bool isUsed = false;
      for (final used in usedStrings) {
        if (used == upper || used.contains(upper)) {
          isUsed = true;
          break;
        }
      }
      if (!isUsed) {
        result.model = upper;
        break;
      }
    }

    return result;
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

                  // 动态计算扫描框尺寸
                  final scanW = portrait ? width * 0.90 : width * 0.70;
                  final scanH = portrait ? scanW * 0.40 : height * 0.60;
                  final scanRect = Rect.fromCenter(
                    center: Offset(width / 2, height / 2),
                    width: scanW,
                    height: scanH,
                  );

                  // 保存扫描框比例，供拍照裁剪使用
                  _scanRatioX = scanRect.left / width;
                  _scanRatioY = scanRect.top / height;
                  _scanRatioW = scanRect.width / width;
                  _scanRatioH = scanRect.height / height;
                  _isPortrait = portrait;

                  return Stack(
                    children: [
                      // Full-screen camera preview
                      Positioned.fill(child: CameraPreview(_controller!)),

                      // Scan frame overlay
                      CustomPaint(
                        painter: ScanFramePainter(scanRect: scanRect),
                        size: Size(width, height),
                      ),

                      // Shutter button (bottom center)
                      Positioned(
                        bottom: portrait ? 40 : 20,
                        left: 0,
                        right: 0,
                        child: Center(
                          child: GestureDetector(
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
                      height: isPortrait ? 120 : 100,
                      width: double.infinity,
                      fit: BoxFit.cover,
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

  static const _fieldLabels = ['型号', 'SN', 'PON SN', 'MAC', '生产日期'];

  List<Widget> _buildFieldRows() {
    if (_finalResult == null) return [];
    return _fieldLabels.asMap().entries.map((entry) {
      final value = _finalResult!.getFieldByIndex(entry.key);
      final displayValue = value != null ? '$value  (已识别)' : '未识别';
      final color = value != null ? Colors.green : Colors.grey;
      final fontWeight = value != null ? FontWeight.w600 : null;
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 80,
              child: Text(
                entry.value,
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
      );
    }).toList();
  }
}
