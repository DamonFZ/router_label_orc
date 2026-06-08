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
  String? cmiitId;
  String? ssid;
  String? gponSn;
  String? deviceId;

  /// 触发条件：5 个字段中任意 2 个匹配即可
  bool get isTrigger => matchCount >= 2;

  /// 成功匹配的字段数量
  int get matchCount {
    int count = 0;
    if (mac != null) count++;
    if (cmiitId != null) count++;
    if (ssid != null) count++;
    if (gponSn != null) count++;
    if (deviceId != null) count++;
    return count;
  }

  /// 展示用的字段列表（包含标签和值）
  List<MapEntry<String, String?>> get fields => [
        const MapEntry('MAC', null), // placeholder, value set below
        const MapEntry('CMIIT ID', null),
        const MapEntry('SSID', null),
        const MapEntry('GPON SN', null),
        const MapEntry('设备标识号', null),
      ];

  String? getMac() => mac;
  String? getCmiitId() => cmiitId;
  String? getSsid() => ssid;
  String? getGponSn() => gponSn;
  String? getDeviceId() => deviceId;

  String? getFieldByIndex(int index) {
    switch (index) {
      case 0:
        return mac;
      case 1:
        return cmiitId;
      case 2:
        return ssid;
      case 3:
        return gponSn;
      case 4:
        return deviceId;
      default:
        return null;
    }
  }

  @override
  bool operator ==(Object other) {
    if (other is! ScanResult) return false;
    return mac == other.mac &&
        cmiitId == other.cmiitId &&
        ssid == other.ssid &&
        gponSn == other.gponSn &&
        deviceId == other.deviceId;
  }

  @override
  int get hashCode => Object.hash(
        mac ?? '',
        cmiitId ?? '',
        ssid ?? '',
        gponSn ?? '',
        deviceId ?? '',
      );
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
  final _macRegex = RegExp(r'[0-9A-F]{2}[:-][0-9A-F]{2}[:-][0-9A-F]{2}[:-][0-9A-F]{2}[:-][0-9A-F]{2}[:-][0-9A-F]{2}');
  final _cmiitRegex = RegExp(r'20\d{2}[A-Z]{2}\d{4,}');
  final _ssidRegex = RegExp(r'(CMCC|ChinaNet)-[a-zA-Z0-9]+');
  final _gponSnRegex = RegExp(r'\b[A-Z]{4}[A-Z0-9]{8}\b');
  final _deviceIdRegex = RegExp(r'\b[A-Z0-9]{16,24}\b');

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

  /// 当前设备物理方向（用于 InputImage 旋转计算）
  DeviceOrientation? _currentOrientation;

  @override
  void initState() {
    super.initState();
    _initCamera();
  }

  @override
  void dispose() {
    _controller?.stopImageStream();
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

    // Collect all potential matches to filter out duplicates / substrings
    final macMatches = <String>{};
    final deviceIdMatches = <String>{};

    // MAC address
    for (final match in _macRegex.allMatches(text)) {
      final value = match.group(0)?.toUpperCase();
      if (value != null && value.isNotEmpty) macMatches.add(value);
    }

    // Device ID (16-24 chars) — exclude MAC addresses and shorter substrings
    for (final match in _deviceIdRegex.allMatches(text)) {
      final value = match.group(0);
      if (value == null) continue;
      // Skip if this matches any MAC address (remove colons/dashes)
      final normalizedMac = value.replaceAll(RegExp(r'[:-]'), '');
      bool isMac = false;
      for (final mac in macMatches) {
        if (mac.replaceAll(RegExp(r'[:-]'), '') == normalizedMac) {
          isMac = true;
          break;
        }
      }
      if (!isMac) {
        deviceIdMatches.add(value);
      }
    }

    result.mac = macMatches.isNotEmpty ? macMatches.first : null;
    result.deviceId = deviceIdMatches.isNotEmpty ? deviceIdMatches.first : null;

    // CMIIT ID
    final cmiitMatch = _cmiitRegex.firstMatch(text);
    if (cmiitMatch != null) {
      result.cmiitId = cmiitMatch.group(0);
    }

    // SSID
    final ssidMatch = _ssidRegex.firstMatch(text);
    if (ssidMatch != null) {
      result.ssid = ssidMatch.group(0);
    }

    // GPON SN
    final gponMatch = _gponSnRegex.firstMatch(text);
    if (gponMatch != null) {
      final value = gponMatch.group(0);
      // Exclude if it's a substring of deviceId
      if (result.deviceId == null || !result.deviceId!.contains(value!)) {
        result.gponSn = value;
      }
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
    debugPrint('CMIIT ID: ${_finalResult?.cmiitId ?? "未识别"}');
    debugPrint('SSID: ${_finalResult?.ssid ?? "未识别"}');
    debugPrint('GPON SN: ${_finalResult?.gponSn ?? "未识别"}');
    debugPrint('设备标识号: ${_finalResult?.deviceId ?? "未识别"}');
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
      final orientation = _currentOrientation ?? _controller!.value.deviceOrientation;
      var rotationCompensation = _orientations[orientation];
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
                  final isPortrait = orientation == Orientation.portrait;
                  _currentOrientation = isPortrait
                      ? DeviceOrientation.portraitUp
                      : DeviceOrientation.landscapeLeft;
                  final width = MediaQuery.of(context).size.width;
                  final height = MediaQuery.of(context).size.height;

                  // 动态计算扫描框尺寸
                  final scanWidth = isPortrait ? width * 0.90 : width * 0.70;
                  final scanHeight =
                      isPortrait ? scanWidth * 0.40 : height * 0.60;

                  final cameraWidth = width;
                  final cameraHeight =
                      isPortrait ? height * 0.55 : height * 0.70;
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
                                  painter: ScanFramePainter(scanRect: scanRect),
                                  size: Size(cameraWidth, cameraHeight),
                                ),
                              ],
                            ),
                          ),
                          Expanded(
                            child: Container(
                              color: Colors.grey[100],
                              padding: const EdgeInsets.all(12),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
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
                                            itemBuilder: (context, index) {
                                              return Padding(
                                                padding:
                                                    const EdgeInsets.symmetric(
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

  static const _fieldLabels = ['MAC', 'CMIIT ID', 'SSID', 'GPON SN', '设备标识号'];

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
