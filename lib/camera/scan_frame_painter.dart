import 'package:flutter/material.dart';

class ScanFramePainter extends CustomPainter {
  final Rect scanRect;

  ScanFramePainter({required this.scanRect});

  @override
  void paint(Canvas canvas, Size size) {
    final scanPath = Path()
      ..addRRect(RRect.fromRectAndRadius(scanRect, const Radius.circular(12)));

    // Draw semi-transparent dark overlay with cutout
    final overlayPath = Path.combine(
      PathOperation.difference,
      Path()..addRect(Rect.fromLTWH(0, 0, size.width, size.height)),
      scanPath,
    );

    canvas.drawPath(
      overlayPath,
      Paint()..color = Colors.black54,
    );

    // Draw green corner lines
    const cornerLength = 20.0;
    const cornerStrokeWidth = 4.0;
    final cornerPaint = Paint()
      ..color = Colors.green
      ..strokeWidth = cornerStrokeWidth
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    final r = scanRect;

    // Top-left corner
    canvas.drawLine(
      Offset(r.left, r.top + cornerLength),
      Offset(r.left, r.top),
      cornerPaint,
    );
    canvas.drawLine(
      Offset(r.left, r.top),
      Offset(r.left + cornerLength, r.top),
      cornerPaint,
    );

    // Top-right corner
    canvas.drawLine(
      Offset(r.right - cornerLength, r.top),
      Offset(r.right, r.top),
      cornerPaint,
    );
    canvas.drawLine(
      Offset(r.right, r.top),
      Offset(r.right, r.top + cornerLength),
      cornerPaint,
    );

    // Bottom-left corner
    canvas.drawLine(
      Offset(r.left, r.bottom - cornerLength),
      Offset(r.left, r.bottom),
      cornerPaint,
    );
    canvas.drawLine(
      Offset(r.left, r.bottom),
      Offset(r.left + cornerLength, r.bottom),
      cornerPaint,
    );

    // Bottom-right corner
    canvas.drawLine(
      Offset(r.right - cornerLength, r.bottom),
      Offset(r.right, r.bottom),
      cornerPaint,
    );
    canvas.drawLine(
      Offset(r.right, r.bottom - cornerLength),
      Offset(r.right, r.bottom),
      cornerPaint,
    );
  }

  @override
  bool shouldRepaint(covariant ScanFramePainter oldDelegate) =>
      oldDelegate.scanRect != scanRect;
}
