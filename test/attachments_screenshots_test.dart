// Screenshots for the report. Skipped unless RUNMYAI_SCREENSHOTS is set;
// then each test pumps the real widget and writes a PNG into
// RUNMYAI_SCREENSHOT_DIR (created if needed).
// Run: RUNMYAI_SCREENSHOTS=1 RUNMYAI_SCREENSHOT_DIR=/tmp/shots flutter test test/attachments_screenshots_test.dart
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show FontLoader;
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/attachments.dart';
import 'package:runmyai/theme.dart';
import 'package:runmyai/ui/attachment_widgets.dart';
import 'package:runmyai/ui/pdf_password_dialog.dart';

const _enabled = bool.fromEnvironment('RUNMYAI_SCREENSHOTS');
const _dir = String.fromEnvironment('RUNMYAI_SCREENSHOT_DIR', defaultValue: '/tmp/opencode/att84-shots');

Future<void> _shoot(WidgetTester tester, String name) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(const Key('shot')));
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    final dir = Directory(_dir)..createSync(recursive: true);
    File('${dir.path}/$name').writeAsBytesSync(bytes!.buffer.asUint8List());
    image.dispose();
  });
}

/// The test environment has no system fonts (glyphs render as boxes), so load
/// a real one under the theme's fallback family name before pumping.
Future<void> _loadFont() async {
  const path = '/usr/share/fonts/liberation-sans-fonts/LiberationSans-Regular.ttf';
  final file = File(path);
  if (!file.existsSync()) return;
  final bytes = await file.readAsBytes();
  for (final family in ['Roboto', 'Ubuntu', 'Cantarell', 'DejaVu Sans', 'Liberation Sans']) {
    final loader = FontLoader(family)..addFont(Future.value(bytes.buffer.asByteData()));
    await loader.load();
  }
}

ChatAttachment _image(String id, ImageQualityMode mode) => ChatAttachment(
  id: id,
  name: 'photo-$id.jpg',
  kind: AttachmentKind.image,
  mimeType: 'image/png',
  sizeBytes: 12345,
  formatLabel: 'JPG',
  estimatedTokens: 800,
  qualityMode: mode,
  imageParts: const [
    AttachmentImagePart(mimeType: 'image/png', width: 768, height: 512, estimatedTokens: 800),
  ],
);

void main() {
  testWidgets(
    'screenshot: image quality choices incl. Maximum',
    (tester) async {
      await tester.runAsync(_loadFont);
      tester.view.physicalSize = const Size(760, 260);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            backgroundColor: Colors.white,
            body: RepaintBoundary(
              key: const Key('shot'),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: DraftAttachmentsStrip(
                  attachments: [
                    _image('a', ImageQualityMode.auto),
                    _image('b', ImageQualityMode.highText),
                    _image('c', ImageQualityMode.maximum),
                    _image('d', ImageQualityMode.compact),
                  ],
                  dataDir: null,
                  imagesReady: true,
                  busy: false,
                  onRemove: (_) {},
                  onCycleImageMode: (_) {},
                  onTogglePdfMode: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await _shoot(tester, 'maximum-quality.png');
    },
    skip: !_enabled,
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    'screenshot: PDF password box (wrong attempt)',
    (tester) async {
      await tester.runAsync(_loadFont);
      tester.view.physicalSize = const Size(760, 420);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            backgroundColor: Colors.white,
            body: RepaintBoundary(
              key: const Key('shot'),
              child: const Center(child: PdfPasswordBox(wrongPassword: true, fileName: 'report.pdf')),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await _shoot(tester, 'pdf-password.png');
    },
    skip: !_enabled,
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
