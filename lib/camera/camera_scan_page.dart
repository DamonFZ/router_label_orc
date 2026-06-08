import 'dart:async';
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

  bool get isComplete => mac != null && sn != null;
  bool get hasAny => mac != null || sn != null || model != null;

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
  bool _isBusy = false;
  String _recognizedText = '';

  // Regex patterns
  final _macRegex = RegExp(r'([0-9A-Fa-f]{2})([:-])([0-9A-Fa-f]{2})([:-])([0-9A-Fa-f]{2})([:-])([0-9A-Fa-f]{2})([:-])([0-9A-Fa-f]{2})([:-])([0-9A-Fa-f]{2})');
  final _snRegex = RegExp(r'\b[A-Z0-9]{10,15}\b');
  final _modelRegex = RegExp(r'\b[A-Z]{1,4}\d{2,4}\b');

  // Debounce: stability counter
  ScanResult? _lastResult;
  int _stabilityCount = 0;
  static const _requiredStability = 3;

  // Capture state
  bool _isCaptured = false;
  XFile? _capturedImage;
  ScanResult? _finalResult;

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
      if (_isBusy) return;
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

      // Extract and validate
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

    // MAC address
    final macMatch = _macRegex.firstMatch(text);
    if (macMatch != null) {
      result.mac = macMatch.group(0)?.toUpperCase();
    }

    // SN code
    final snMatch = _snRegex.firstMatch(text);
    if (snMatch != null) {
      result.sn = snMatch.group(0);
    }

    // Model
    final modelMatch = _modelRegex.firstMatch(text);
    if (modelMatch != null) {
      result.model = modelMatch.group(0);
    }

    return result;
  }

  void _applyDebounce(ScanResult currentResult) {
    if (!currentResult.hasAny || _isCaptured) {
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

  Future<void> _onCaptureSuccess(ScanResult result) async {
    // Stop stream
    await _controller?.stopImageStream();

    // Take picture
    try {
      final image = await _controller!.takePicture();
      _capturedImage = image;
    } catch (e) {
      debugPrint('Failed to capture image: $e');
    }

    _finalResult = result;
    _isCaptured = true;

    if (mounted) {
      setState(() {});
      _showResultDialog();
    }
  }

  Future<void> _showResultDialog() async {
    return showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('识别成功'),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_capturedImage != null) ...[
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Image.file(
                    File(_capturedImage!.path),
                    height: 200,
                    width: double.infinity,
                    fit: BoxFit.cover,
                  ),
                ),
                const SizedBox(height: 12),
              ],
              if (_finalResult?.mac != null)
                _infoRow('MAC', _finalResult!.mac!),
              if (_finalResult?.sn != null)
                _infoRow('SN', _finalResult!.sn!),
              if (_finalResult?.model != null)
                _infoRow('型号', _finalResult!.model!),
              if (!_finalResult!.hasAny)
                const Text('未提取到有效数据', style: TextStyle(color: Colors.red)),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              _resetScan();
            },
            child: const Text('重试'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              // TODO: handle confirmed result
            },
            child: const Text('确认'),
          ),
        ],
      ),
    );
  }

  Widget _infoRow(String label, String value) {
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
            child: Text(value, style: const TextStyle(fontSize: 14)),
          ),
        ],
      ),
    );
  }

  Future<void> _resetScan() async {
    _isCaptured = false;
    _capturedImage = null;
    _finalResult = null;
    _lastResult = null;
    _stabilityCount = 0;
    setState(() {});
    _startImageStream();
  }

  InputImage? _inputImageFromCameraImage(CameraImage image) {
    final camera = _controller!.description;
    final sensorOrientation = camera.sensorOrientation;

    InputImageRotation? rotation;
    if (Platform.isIOS) {
      rotation = InputImageRotationValue.fromRawValue(sensorOrientation);
    } else if (Platform.isAndroid) {
      var rotationCompensation = _orientations[_controller!.value.deviceOrientation];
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
    return Scaffold(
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

                return Column(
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
                            size: size,
                          ),
                          if (_isCaptured)
                            Container(
                              color: Colors.black54,
                              alignment: Alignment.center,
                              child: const Text(
                                '已捕获，处理中...',
                                style: TextStyle(color: Colors.white, fontSize: 16),
                              ),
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
                                if (_stabilityCount > 0)
                                  Text(
                                    '稳定性: $_stabilityCount/$_requiredStability',
                                    style: TextStyle(
                                      color: _stabilityCount >= _requiredStability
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
                                        style: TextStyle(color: Colors.grey),
                                      ),
                                    )
                                  : ListView.builder(
                                      itemCount: lines.length,
                                      itemBuilder: (context, index) {
                                        return Padding(
                                          padding: const EdgeInsets.symmetric(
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
                );
              },
            );
          }

          return const Center(child: CircularProgressIndicator());
        },
      ),
    );
  }
}
