import 'dart:io';
import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'scan_frame_painter.dart';

class CameraScanPage extends StatefulWidget {
  const CameraScanPage({super.key});

  @override
  State<CameraScanPage> createState() => _CameraScanPageState();
}

/// Structured data extracted from OCR
class ScanResult {
  String? mac;
  String? sn;
  String? model;

  /// 业务最低要求：MAC 或 SN 任一有效即可
  bool get isTrigger => mac != null || sn != null;

  @override
  bool operator ==(Object other) {
    if (other is! ScanResult) return false;
    return mac == other.mac && sn == other.sn && model == other.model;
  }

  @override
  int get hashCode => Object.hash(mac ?? '', sn ?? '', model ?? '');
}

class _CameraScanPageState extends State<CameraScanPage> {
  CameraController? _controller;
  Future<void>? _initializeControllerFuture;

  final TextRecognizer _textRecognizer =
      TextRecognizer(script: TextRecognitionScript.latin);

  // --- OCR throttle ---
  bool _isBusy = false;
  String _recognizedText = '';

  // --- Regex patterns ---
  final _macRegex = RegExp(
      r'([0-9A-Fa-f]{2})([:-])([0-9A-Fa-f]{2})([:-])([0-9A-Fa-f]{2})([:-])([0-9A-Fa-f]{2})([:-])([0-9A-Fa-f]{2})([:-])([0-9A-Fa-f]{2})');
  final _snRegex = RegExp(r'\b[A-Z0-9]{10,15}\b');
  final _modelRegex = RegExp(r'\b[A-Z]{1,4}\d{2,4}\b');

  // --- Debounce ---
  ScanResult? _lastResult;
  int _stabilityCount = 0;
  static const _requiredStability = 3;

  // --- Capture / Confirm state machine ---
  bool _isProcessing = false; // 拦截后续帧处理
  bool _showConfirmDialog = false; // 是否展示确认面板
  XFile? _capturedImage;
  ScanResult? _finalResult;

  final _scaffoldKey = GlobalKey<ScaffoldMessengerState>();

  @override
  void initState() {
    super.initState();
    _initCamera();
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
      imageFormatGroup: Platform.isAndroid
          ? ImageFormatGroup.nv21
          : ImageFormatGroup.bgra8888,
    );

    _initializeControllerFuture = _controller!.initialize().then((_) {
      if (!mounted) return;
      _controller!.setFlashMode(FlashMode.off);
      _startImageStream();
      setState(() {});
    }).catchError((error) {
      debugPrint('Camera initialization failed: $error');
    });
  }

  void _startImageStream() {
    if (_controller == null || !_controller!.value.isInitialized) return;

    _controller!.startImageStream((CameraImage image) {
      if (_isBusy || _isProcessing) return;
      _isBusy = true;
      _processImage(image);
    });
  }

  Future<void> _processImage(CameraImage image) async {
    try {
      final inputImage = _inputImageFromCameraImage(image);
      if (inputImage == null) {
        _isBusy = false;
        return;
      }

      final RecognizedText recognizedText =
          await _textRecognizer.processImage(inputImage);

      if (!mounted) return;

      final text = recognizedText.text;
      setState(() {
        _recognizedText = text;
      });

      final currentResult = _extractData(text);
      _applyDebounce(currentResult);
    } catch (e) {
      debugPrint('OCR processing error: $e');
    } finally {
      _isBusy = false;
    }
  }

  ScanResult _extractData(String text) {
    final result = ScanResult();

    final macMatch = _macRegex.firstMatch(text);
    if (macMatch != null) {
      result.mac = macMatch.group(0)?.toUpperCase();
    }

    final snMatch = _snRegex.firstMatch(text);
    if (snMatch != null) {
      result.sn = snMatch.group(0);
    }

    final modelMatch = _modelRegex.firstMatch(text);
    if (modelMatch != null) {
      result.model = modelMatch.group(0);
    }

    return result;
  }

  void _applyDebounce(ScanResult currentResult) {
    // 未满足触发条件或正在处理中，重置
    if (!currentResult.isTrigger || _isProcessing) {
      _lastResult = null;
      _stabilityCount = 0;
      return;
    }

    if (currentResult == _lastResult) {
      _stabilityCount++;
      if (_stabilityCount >= _requiredStability) {
        _onCaptureSuccess(currentResult);
      }
    } else {
      _lastResult = currentResult;
      _stabilityCount = 1;
    }
  }

  /// 识别成功后的严格异步顺序：
  /// 1. isProcessing = true 拦截帧
  /// 2. stopImageStream
  /// 3. takePicture
  /// 4. pausePreview
  /// 5. setState 切换到确认面板
  Future<void> _onCaptureSuccess(ScanResult result) async {
    _isProcessing = true;

    // Step 1: 停止图像流
    await _controller?.stopImageStream();

    // Step 2: 高清拍照
    XFile? image;
    try {
      image = await _controller!.takePicture();
    } catch (e) {
      debugPrint('Failed to capture image: $e');
    }

    // Step 3: 冻结预览
    try {
      await _controller!.pausePreview();
    } catch (e) {
      debugPrint('Failed to pause preview: $e');
    }

    // Step 4: 保存数据，切换状态
    _capturedImage = image;
    _finalResult = result;

    if (mounted) {
      setState(() {
        _showConfirmDialog = true;
      });
    }
  }

  /// 重试：清空数据 -> 恢复预览 -> 重新开流
  Future<void> _retryScan() async {
    _capturedImage = null;
    _finalResult = null;
    _lastResult = null;
    _stabilityCount = 0;
    _showConfirmDialog = false;

    try {
      await _controller?.resumePreview();
    } catch (e) {
      debugPrint('Failed to resume preview: $e');
    }

    _isProcessing = false;

    if (mounted) {
      setState(() {});
      _startImageStream();
    }
  }

  /// 确认：打印数据，提示用户
  void _confirmResult() {
    debugPrint('=== 确认识别结果 ===');
    debugPrint('MAC: ${_finalResult?.mac ?? "未识别"}');
    debugPrint('SN: ${_finalResult?.sn ?? "未识别"}');
    debugPrint('型号: ${_finalResult?.model ?? "未识别"}');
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

  InputImage? _inputImageFromCameraImage(CameraImage image) {
    final camera = _controller!.description;
    final sensorOrientation = camera.sensorOrientation;

    InputImageRotation? rotation;
    if (Platform.isIOS) {
      rotation = InputImageRotationValue.fromRawValue(sensorOrientation);
    } else if (Platform.isAndroid) {
      var rotationCompensation =
          _orientations[_controller!.value.deviceOrientation];
      if (rotationCompensation == null) return null;
      if (camera.lensDirection == CameraLensDirection.front) {
        rotationCompensation = (sensorOrientation + rotationCompensation) % 360;
      } else {
        rotationCompensation =
            (sensorOrientation - rotationCompensation + 360) % 360;
      }
      rotation = InputImageRotationValue.fromRawValue(rotationCompensation);
    }
    if (rotation == null) return null;

    final format = InputImageFormatValue.fromRawValue(image.format.raw);
    if (format == null ||
        (Platform.isAndroid && format != InputImageFormat.nv21) ||
        (Platform.isIOS && format != InputImageFormat.bgra8888)) {
      return null;
    }

    if (image.planes.length != 1) return null;
    final plane = image.planes.first;

    return InputImage.fromBytes(
      bytes: plane.bytes,
      metadata: InputImageMetadata(
        size: Size(image.width.toDouble(), image.height.toDouble()),
        rotation: rotation,
        format: format,
        bytesPerRow: plane.bytesPerRow,
      ),
    );
  }

  final Map<DeviceOrientation, int> _orientations = {
    DeviceOrientation.portraitUp: 0,
    DeviceOrientation.landscapeLeft: 90,
    DeviceOrientation.portraitDown: 180,
    DeviceOrientation.landscapeRight: 270,
  };

  @override
  void dispose() {
    _controller?.stopImageStream();
    _controller?.dispose();
    _textRecognizer.close();
    super.dispose();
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
              return LayoutBuilder(
                builder: (context, constraints) {
                  final totalHeight = constraints.biggest.height;
                  final cameraHeight = totalHeight * 0.55;
                  final cameraWidth = constraints.biggest.width;
                  final size = Size(cameraWidth, cameraHeight);

                  final scanWidth = cameraWidth * 0.75;
                  final scanHeight = scanWidth * (2 / 3);
                  final scanRect = Rect.fromCenter(
                    center: Offset(cameraWidth / 2, cameraHeight / 2),
                    width: scanWidth,
                    height: scanHeight,
                  );

                  final lines = _recognizedText.isEmpty
                      ? <String>[]
                      : _recognizedText
                          .split('\n')
                          .where((l) => l.trim().isNotEmpty)
                          .toList();

                  return Stack(
                    children: [
                      // Background: camera preview + scan frame
                      Column(
                        children: [
                          SizedBox(
                            height: cameraHeight,
                            width: cameraWidth,
                            child: Stack(
                              children: [
                                Positioned.fill(
                                    child: CameraPreview(_controller!)),
                                CustomPaint(
                                  painter:
                                      ScanFramePainter(scanRect: scanRect),
                                  size: size,
                                ),
                              ],
                            ),
                          ),
                          Expanded(
                            child: Container(
                              color: Colors.grey[100],
                              padding: const EdgeInsets.all(12),
                              child: Column(
                                crossAxisAlignment:
                                    CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      const Text(
                                        '识别结果',
                                        style: TextStyle(
                                          fontSize: 16,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                      const Spacer(),
                                      if (_stabilityCount > 0 &&
                                          !_showConfirmDialog)
                                        Text(
                                          '稳定性: $_stabilityCount/$_requiredStability',
                                          style: TextStyle(
                                            color: _stabilityCount >=
                                                    _requiredStability
                                                ? Colors.green
                                                : Colors.orange,
                                            fontSize: 12,
                                          ),
                                        ),
                                    ],
                                  ),
                                  const SizedBox(height: 8),
                                  Expanded(
                                    child: lines.isEmpty
                                        ? const Center(
                                            child: Text(
                                              '请将文字对准扫描框',
                                              style: TextStyle(
                                                  color: Colors.grey),
                                            ),
                                          )
                                        : ListView.builder(
                                            itemCount: lines.length,
                                            itemBuilder:
                                                (context, index) {
                                              return Padding(
                                                padding:
                                                    const EdgeInsets
                                                            .symmetric(
                                                        vertical: 2),
                                                child: Text(
                                                  lines[index],
                                                  style: const TextStyle(
                                                      fontSize: 14),
                                                ),
                                              );
                                            },
                                          ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                      // Overlay: confirm panel
                      if (_showConfirmDialog)
                        _buildConfirmPanel(),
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
            constraints: const BoxConstraints(maxHeight: 400),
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
                const SizedBox(height: 16),

                // Thumbnail
                if (_capturedImage != null)
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: Image.file(
                      File(_capturedImage!.path),
                      height: 140,
                      width: double.infinity,
                      fit: BoxFit.cover,
                    ),
                  ),
                if (_capturedImage != null) const SizedBox(height: 16),

                // Extracted data
                if (_finalResult?.mac != null)
                  _infoRow('MAC', '${_finalResult!.mac!}  (已识别)',
                      Colors.green),
                if (_finalResult?.sn != null)
                  _infoRow('SN', '${_finalResult!.sn!}  (已识别)',
                      Colors.green),
                if (_finalResult?.model != null)
                  _infoRow('型号', _finalResult!.model!, null),
                const SizedBox(height: 16),

                // Buttons
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _retryScan,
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
                        onPressed: _confirmResult,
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

  Widget _infoRow(String label, String value, Color? statusColor) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 50,
            child: Text(
              label,
              style: const TextStyle(
                fontWeight: FontWeight.bold,
                fontSize: 14,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: TextStyle(
                fontSize: 14,
                color: statusColor,
                fontWeight:
                    statusColor != null ? FontWeight.w600 : null,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
