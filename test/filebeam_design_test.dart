import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:p2p_file_transfer/screens/sender_screen.dart';
import 'package:p2p_file_transfer/services/user_service.dart';
import 'package:p2p_file_transfer/widgets/filebeam_design.dart';

void main() {
  for (final hasRequest in [false, true]) {
    testWidgets('incoming requests appear above Add files ($hasRequest)', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SenderScreen(
              incomingRequests: [
                if (hasRequest)
                  TransferNotification(
                    id: 'request',
                    type: 'transfer_request',
                    fromUid: 'friend',
                    fromUsername: 'friend',
                    read: false,
                    timestamp: DateTime.now(),
                  ),
              ],
              onAllowRequest: (_) async {},
              onDenyRequest: (_) async {},
              onRefresh: () async {},
            ),
          ),
        ),
      );

      final incoming = find.text(
        hasRequest ? 'Incoming transfers' : 'Incoming requests',
      );
      expect(
        tester.getTopLeft(incoming).dy,
        lessThan(tester.getTopLeft(find.text('Add files')).dy),
      );
    });
  }

  testWidgets('transfer actions remain reachable on a short screen', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 430);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    var copied = false;

    await tester.pumpWidget(
      MaterialApp(
        theme: fileBeamDesign(ThemeData.dark()),
        home: Scaffold(
          body: FileBeamFlow(
            content: [
              const FileBeamSummary(title: 'Scan to connect'),
              const SizedBox(height: 410),
            ],
            actions: [
              FilledButton(onPressed: () {}, child: const Text('Share link')),
              OutlinedButton(
                onPressed: () => copied = true,
                child: const Text('Copy link'),
              ),
            ],
          ),
        ),
      ),
    );

    expect(find.text('Scan to connect'), findsOneWidget);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -360));
    await tester.pumpAndSettle();
    expect(find.text('Copy link').hitTestable(), findsOneWidget);
    await tester.tap(find.text('Copy link'));
    await tester.pump();
    expect(copied, isTrue);
    expect(tester.takeException(), isNull);
  });

  test('the three bundled transfer SVGs compile', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    for (final glyph in FileBeamTransferGlyph.values) {
      final loader = SvgAssetLoader(
        'assets/transfer_icons/${glyph.assetName}.svg',
      );
      final bytes = await loader.loadBytes(null);
      expect(bytes.lengthInBytes, greaterThan(0));
    }
  });

  testWidgets('transfer icons keep rendering without their SVGs', (
    tester,
  ) async {
    final bundle = _MissingTransferIconBundle();

    await tester.pumpWidget(
      MaterialApp(
        home: DefaultAssetBundle(
          bundle: bundle,
          child: Scaffold(
            body: Row(
              children: [
                for (final glyph in FileBeamTransferGlyph.values)
                  FileBeamTransferIcon(glyph: glyph, color: Colors.white),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    for (final glyph in FileBeamTransferGlyph.values) {
      expect(
        bundle.requested,
        contains('assets/transfer_icons/${glyph.assetName}.svg'),
      );
      expect(find.byIcon(glyph.fallback), findsOneWidget);
    }
    expect(tester.takeException(), isNull);
  });

  test('Indigo & Teal keeps primary labels white and styles navigation', () {
    final redesigned = fileBeamDesign(ThemeData.dark());

    expect(
      redesigned.navigationBarTheme.indicatorColor,
      const Color(0xFF444584),
    );
    expect(redesigned.scaffoldBackgroundColor, const Color(0xFF111218));
    expect(redesigned.colorScheme.tertiary, const Color(0xFF73DEC8));
    expect(
      redesigned.filledButtonTheme.style?.backgroundColor?.resolve({}),
      fileBeamIndigo,
    );
    expect(
      redesigned.filledButtonTheme.style?.foregroundColor?.resolve({}),
      Colors.white,
    );
    expect(
      redesigned.outlinedButtonTheme.style?.side?.resolve({})?.color,
      fileBeamOutline,
    );
  });
}

class _MissingTransferIconBundle extends CachingAssetBundle {
  final requested = <String>{};

  @override
  Future<ByteData> load(String key) async {
    if (key == 'AssetManifest.bin') {
      return const StandardMessageCodec().encodeMessage(<String, Object>{})!;
    }
    requested.add(key);
    throw FlutterError('Missing asset: $key');
  }
}
