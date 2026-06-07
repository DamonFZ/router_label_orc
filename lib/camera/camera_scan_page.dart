import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'scan_frame_painter.dart';

class CameraScanPage extends StatefulWidget {
  const CameraScanPage({super.key});

  @override
  State<CameraScanPage> createState() => _CameraScanPageState();
}

class _CameraScanPageState extends State<CameraScanPage> {
  CameraController? _controller;
  Future<void>? _initializeControllerFuture;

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
      debugPrint('接收到新帧');
    });
  }

  @override
  void dispose() {
    _controller?.stopImageStream();
    _controller?.dispose();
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
                final size = constraints.biggest;
                final scanWidth = size.width * 0.75;
                final scanHeight = scanWidth * (2 / 3);
                final scanRect = Rect.fromCenter(
                  center: Offset(size.width / 2, size.height / 2),
                  width: scanWidth,
                  height: scanHeight,
                );

                return Stack(
                  children: [
                    CameraPreview(_controller!),
                    CustomPaint(
                      painter: ScanFramePainter(scanRect: scanRect),
                      size: size,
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
