import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proxy_app/main.dart';

/// Renders the real home page to test/goldens/home.png when run with
/// `flutter test --update-goldens test/golden_test.dart`.
/// Chinese glyphs may fall back in the test font; on-device rendering uses
/// the system CJK font.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    final fontsDir = Platform.environment['FLUTTER_MATERIAL_FONTS'];
    if (fontsDir != null) {
      final loader = FontLoader('Roboto')
        ..addFont(File('$fontsDir/Roboto-Regular.ttf').readAsBytes().then(ByteData.sublistView))
        ..addFont(File('$fontsDir/Roboto-Bold.ttf').readAsBytes().then(ByteData.sublistView));
      const cjk = '/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc';
      if (File(cjk).existsSync()) {
        loader.addFont(File(cjk).readAsBytes().then(ByteData.sublistView));
      }
      await loader.load();
      final mono = FontLoader('monospace')
        ..addFont(File('$fontsDir/Roboto-Regular.ttf').readAsBytes().then(ByteData.sublistView));
      await mono.load();
      final icons = FontLoader('MaterialIcons')
        ..addFont(
            File('$fontsDir/MaterialIcons-Regular.otf').readAsBytes().then(ByteData.sublistView));
      await icons.load();
    }
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('proxyapp/core'), (call) async {
      return switch (call.method) {
        'storageDir' => Directory.systemTemp.path,
        'coreStatus' => {'libPresent': false, 'abi': 'arm64-v8a'},
        'vpnRunning' => false,
        _ => null,
      };
    });
  });

  testWidgets('home page preview', (tester) async {
    tester.view.physicalSize = const Size(1080, 2280);
    tester.view.devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const ProxyApp());
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 500)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await expectLater(find.byType(ProxyApp), matchesGoldenFile('goldens/home.png'));
  });
}
